defmodule Snodo.Extensions.Events.Webhook.Delivery do
  @moduledoc """
  Makes one attempt to deliver a signed message for a live webhook subscription.

  The application rechecks the subscription's authorization and receiver
  consent and supplies the HTTP sender. Use the same lease record and
  message on each attempt. The store checks that the lease is live and
  signs with its current secrets. The caller owns retry scheduling and
  cursor advancement.
  """

  alias Snodo.Extensions.Events.Webhook.{Message, SubscriptionKey, SubscriptionStore}
  alias Snodo.Extensions.Events.Webhook.SubscriptionStore.Record

  @type transport_failure :: :connection_refused | :timeout | :tls_error
  @type authorizer :: (SubscriptionKey.t() -> :ok | :forbidden)
  @type sender ::
          (String.t(), Message.attempt() -> {:ok, 200..599} | {:error, transport_failure()})
  @type option :: {:authorize, authorizer()} | {:send, sender()}

  @type outcome ::
          :acknowledged
          | {:abandon, :gone | :payload_too_large}
          | {:retry, :http_4xx | :http_5xx | transport_failure()}
          | {:error,
             :forbidden
             | :invalid_authorization
             | :inactive_subscription
             | :invalid_message
             | :signing_failed
             | :store_unavailable
             | :invalid_sender_response}

  @typedoc false
  @type worker_outcome :: outcome() | {:retry, :redirect}

  @doc """
  Delivers one attempt with the required `:authorize` and `:send` callbacks.

  `:authorize` receives the subscription key and checks current access and
  callback approval. `:send` receives the exact HTTPS URL and signed POST
  attempt. The sender connects directly to an IP validated for this attempt,
  preserves the original HTTP Host and TLS server name, and follows no
  redirects. It sends the supplied body bytes and bounds connection and
  response time. It returns the final status or a defined transport failure.

  A 2xx status acknowledges the message. A 410 or 413 abandons it. The
  other final HTTP statuses and known transport failures are retryable.
  A sender exception or exit returns `{:retry, :connection_refused}`.
  """
  @spec attempt(GenServer.server(), Record.t(), Message.t(), [option()]) :: outcome()
  def attempt(store, %Record{} = record, %Message{} = message, opts) do
    deliver(store, record, message, opts, &outcome/1)
  end

  @doc false
  @spec attempt_for_worker(GenServer.server(), Record.t(), Message.t(), [option()]) ::
          worker_outcome()
  def attempt_for_worker(store, %Record{} = record, %Message{} = message, opts) do
    deliver(store, record, message, opts, &worker_outcome/1)
  end

  defp deliver(store, record, message, opts, classify) do
    authorize = Keyword.fetch!(opts, :authorize)
    send = Keyword.fetch!(opts, :send)

    with :ok <- authorized(authorize.(record.key)),
         {:ok, signed} <- sign(store, record, message) do
      send_attempt(send, record.key.url, signed, classify)
    end
  end

  defp send_attempt(send, url, signed, classify) do
    classify.(send.(url, signed))
  rescue
    _error -> {:retry, :connection_refused}
  catch
    :exit, _reason -> {:retry, :connection_refused}
  end

  defp worker_outcome({:ok, status}) when status in 300..399, do: {:retry, :redirect}
  defp worker_outcome(result), do: outcome(result)

  defp authorized(:ok), do: :ok
  defp authorized(:forbidden), do: {:error, :forbidden}
  defp authorized(_invalid), do: {:error, :invalid_authorization}

  defp sign(store, record, message) do
    case SubscriptionStore.sign(store, record, message) do
      {:ok, _signed} = success -> success
      :not_found -> {:error, :inactive_subscription}
      {:error, :invalid_subscription_id} -> {:error, :invalid_message}
      {:error, _reason} -> {:error, :signing_failed}
    end
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :store_unavailable}
  end

  defp outcome({:ok, status}) when status in 200..299, do: :acknowledged
  defp outcome({:ok, 410}), do: {:abandon, :gone}
  defp outcome({:ok, 413}), do: {:abandon, :payload_too_large}
  defp outcome({:ok, status}) when status in 300..499, do: {:retry, :http_4xx}
  defp outcome({:ok, status}) when status in 500..599, do: {:retry, :http_5xx}

  defp outcome({:error, reason}) when reason in [:connection_refused, :timeout, :tls_error],
    do: {:retry, reason}

  defp outcome(_invalid), do: {:error, :invalid_sender_response}
end
