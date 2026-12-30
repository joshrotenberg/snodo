defmodule Snodo.Extensions.Events.Webhook.Delivery do
  @moduledoc """
  Delivers signed webhook events and event retirement notices.

  The application rechecks the subscription's authorization and receiver
  consent and supplies the HTTP sender. Use the same lease record and
  message on each attempt. The store checks that the lease is live and
  signs with its current secrets. The caller owns retry scheduling and
  cursor advancement.
  """

  alias Snodo.Error
  alias Snodo.Extensions.Events.Catalog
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

  @doc """
  Ends one webhook lease for a removed event and attempts its terminal notice.

  Close admission for the event name before calling this function on the
  store's node. Keep admission closed until the initial delivery returns.
  The store signs a `NotFound` termination for the last committed grant
  and removes the same lease in one operation. Pass a subscription key to
  end its current lease or a record to end a specific generation. A provisional
  rebuild uses the prior committed grant while it is live. Retiring a matching
  pending lease without a live committed grant returns `{:ok, :no_notice}`.
  A missing lease or record that no longer matches returns
  `{:error, :inactive_subscription}`.

  After the attached worker stops, `:authorize` checks the principal and
  receiver's eligibility for the notice. Use the bounded `:send` callback
  from `attempt/4`. The sender propagates retry-task cancellation to queued
  HTTP work. A request already sent may still reach the receiver.
  The second element of `{:ok, outcome}` reports the initial delivery attempt. The grant is already ended if the recipient
  declines the notice or the sender fails. Retryable failures use the
  webhook retry schedule within ten minutes of retirement and recheck
  authorization on each attempt. An interrupted delivery resumes the same
  retry slot if the replacement fails before the notice attempt settles.
  Committing a replacement with the same key
  stops further retries on this store. The store tracks at most `:limit`
  retired notices separately from live leases. At capacity, delivery makes
  only the initial attempt.

  The worker gets up to five seconds to stop. If its shutdown cannot be
  confirmed, the error includes the worker PID. If the store retires the
  lease and remains available after losing its reply, the function returns
  `{:error, :notice_unavailable}`. If the store exits, the result is
  `{:error, :store_unavailable}` when the reply is lost.
  """
  @spec retire_event(GenServer.server(), SubscriptionKey.t() | Record.t(), [option()]) ::
          {:ok, outcome() | :no_notice}
          | {:error,
             :event_open
             | :inactive_subscription
             | :invalid_message
             | :notice_unavailable
             | :signing_failed
             | :store_unavailable}
          | {:error, :worker_shutdown_timeout | :worker_shutdown_unconfirmed, pid()}
  def retire_event(store, %Record{key: key} = record, opts),
    do: retire_event(store, record, key, opts)

  def retire_event(store, %SubscriptionKey{} = key, opts),
    do: retire_event(store, key, key, opts)

  defp retire_event(store, subscription, key, opts) do
    authorize = Keyword.fetch!(opts, :authorize)
    send = Keyword.fetch!(opts, :send)
    payload = %{"type" => "terminated", "error" => Error.to_json_rpc(Catalog.not_found_error())}

    with {:ok, notice, worker, message_id} <-
           claim_retirement(store, subscription, key.id, payload) do
      result =
        case SubscriptionStore.await_worker(worker) do
          :ok -> {:ok, send_notice(notice, authorize, send)}
          {:error, reason} -> {:error, reason, worker}
        end

      finish_notice(store, notice, message_id, result, authorize, send)
      result
    end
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

  defp claim_retirement(store, subscription, id, payload) do
    with {:ok, message} <- Message.new(id, payload),
         {:ok, notice, worker} <-
           request_retirement(store, subscription, message) do
      {:ok, notice, worker, message.id}
    else
      {:error, reason} when reason in [:event_open, :notice_unavailable, :store_unavailable] ->
        {:error, reason}

      {:error, reason}
      when reason in [:invalid_subscription_id, :invalid_payload, :payload_too_large] ->
        {:error, :invalid_message}

      :not_found ->
        {:error, :inactive_subscription}

      {:error, _reason} ->
        {:error, :signing_failed}
    end
  end

  defp request_retirement(store, subscription, message) do
    if function_exported?(SubscriptionStore, :sign_and_retire, 4) do
      SubscriptionStore.sign_and_retire(store, subscription, message, true)
    else
      SubscriptionStore.sign_and_retire(store, subscription, message)
    end
  end

  defp send_notice(:no_notice, _authorize, _send), do: :no_notice

  defp send_notice({key, signed}, authorize, send) do
    with :ok <- authorize_notice(authorize, key) do
      send_terminal(key, signed, send)
    end
  end

  defp finish_notice(_store, :no_notice, _message_id, _result, _authorize, _send), do: :ok

  defp finish_notice(store, {key, _signed}, message_id, result, authorize, send) do
    if function_exported?(SubscriptionStore, :finish_retirement, 4) do
      retry = notice_retry(result, key, message_id, authorize, send)
      SubscriptionStore.finish_retirement(store, key, message_id, retry)
    end
  end

  defp notice_retry({:ok, {:retry, _reason}}, key, message_id, authorize, send) do
    fn store, progress, deadline ->
      retry_notice(store, key, message_id, progress, deadline, authorize, send)
    end
  end

  defp notice_retry(_result, _key, _message_id, _authorize, _send), do: nil

  defp retry_notice(
         store,
         key,
         message_id,
         {:waiting, due_at, [_ | rest]},
         deadline,
         authorize,
         send
       )
       when due_at < deadline do
    remaining = max(0, due_at - System.monotonic_time(:millisecond))

    receive do
    after
      remaining ->
        result =
          if System.monotonic_time(:millisecond) < deadline,
            do: retry_attempt(store, key, message_id, authorize, send),
            else: :expired

        progress = next_retry_progress(result, rest, deadline)
        SubscriptionStore.track_retirement_retry(store, key, message_id, progress)
        retry_notice(store, key, message_id, progress, deadline, authorize, send)
    end
  end

  defp retry_notice(_store, _key, _message_id, _settled, _deadline, _authorize, _send),
    do: :ok

  defp next_retry_progress({:retry, _reason}, [delay | _] = delays, deadline) do
    due_at = System.monotonic_time(:millisecond) + delay
    if due_at < deadline, do: {:waiting, due_at, delays}, else: :done
  end

  defp next_retry_progress(_result, _remaining, _deadline), do: :done

  defp retry_attempt(store, key, message_id, authorize, send) do
    with :ok <- authorize_notice(authorize, key),
         {:ok, signed, deadline} <-
           SubscriptionStore.sign_retirement_retry(store, key, message_id),
         true <- System.monotonic_time(:millisecond) < deadline do
      send_terminal(key, signed, send)
    end
  end

  defp send_terminal(key, signed, send) do
    send_attempt(send, key.url, signed, &outcome/1)
  catch
    :throw, _reason -> {:error, :invalid_sender_response}
  end

  defp authorize_notice(authorize, key) do
    authorized(authorize.(key))
  rescue
    _exception -> {:error, :invalid_authorization}
  catch
    _kind, _reason -> {:error, :invalid_authorization}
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
