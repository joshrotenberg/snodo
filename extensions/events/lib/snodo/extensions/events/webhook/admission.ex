defmodule Snodo.Extensions.Events.Webhook.Admission do
  @moduledoc """
  Admits webhook subscriptions for explicitly approved callbacks.

  Applications provide an authenticated principal resolver, an event
  authorization callback, and a server-configured allowlist. The allowlist
  expresses receiver consent for an exact principal and HTTPS URL pair.
  Use a supervised `Snodo.Extensions.Events.Webhook.SubscriptionStore` for
  live leases.
  """

  alias Snodo.{Context, Error}
  alias Snodo.Extensions.Events.{Catalog, Request}
  alias Snodo.Extensions.Events.Webhook.{Message, SubscriptionKey, SubscriptionStore}
  alias Snodo.Extensions.Events.Webhook.SubscriptionStore.Record

  @derive {Inspect, only: []}
  @enforce_keys [:store, :get_principal, :authorize, :allowlist]
  defstruct [:store, :get_principal, :authorize, :allowlist]

  @typep principal_resolver :: (Context.t() -> String.t() | nil)
  @typep authorizer :: (String.t(), map(), Context.t() -> :ok | :forbidden | {:error, Error.t()})
  @opaque t :: %__MODULE__{
            store: GenServer.server(),
            get_principal: principal_resolver(),
            authorize: authorizer(),
            allowlist: MapSet.t({String.t(), String.t()})
          }

  @doc """
  Configures webhook admission.

  The required `:get_principal` callback receives the request context and
  returns the authenticated principal's stable identifier or nil. The
  required `:authorize` callback receives the event name, arguments, and
  context. It validates the event and arguments and returns `:ok`,
  `:forbidden`, or `{:error, %Snodo.Error{}}`.

  `:allowlist` contains `{principal, url}` pairs approved by the server
  operator. It defaults to empty and compares both strings as supplied.
  """
  @spec new!(GenServer.server(), keyword()) :: t()
  def new!(store, opts) do
    get_principal = Keyword.fetch!(opts, :get_principal)
    authorize = Keyword.fetch!(opts, :authorize)
    allowlist = Keyword.get(opts, :allowlist, [])

    unless is_function(get_principal, 1) and is_function(authorize, 3) and
             is_list(allowlist) and Enum.all?(allowlist, &allowlist_entry?/1) do
      raise ArgumentError, "Invalid Events webhook admission options"
    end

    %__MODULE__{
      store: store,
      get_principal: get_principal,
      authorize: authorize,
      allowlist: MapSet.new(allowlist)
    }
  end

  @doc """
  Validates an `events/subscribe` payload and creates or refreshes its lease.

  The application owns source startup and cursor tracking. Each call
  authorizes the event and checks callback consent before touching the store.
  """
  @spec subscribe(t(), map(), Context.t()) ::
          {:ok, :created | :refreshed, Record.t()} | {:error, Error.t()}
  def subscribe(%__MODULE__{} = admission, params, %Context{} = context) do
    with_subscribe(admission, params, context, &put_lease/4)
  end

  @doc false
  def with_subscribe(%__MODULE__{} = admission, params, %Context{} = context, admitted) do
    with {:ok, secret, ttl_ms} <- subscription_params(params),
         {:ok, key} <- scoped_key(admission, params, context),
         :ok <- authorize(admission, key, context),
         :ok <- verify_callback(admission, key) do
      admitted.(admission.store, key, secret, ttl_ms)
    end
  end

  @doc false
  def put_lease(store, key, secret, ttl_ms),
    do: persist_lease(fn -> SubscriptionStore.put_verified(store, key, secret, ttl_ms) end)

  @doc false
  def reserve_lease(store, key, secret, ttl_ms, outcome),
    do: persist_lease(fn -> SubscriptionStore.reserve(store, key, secret, ttl_ms, outcome) end)

  @doc false
  def refresh_lease(store, record, worker, secret, ttl, outcome, snapshot),
    do:
      persist_lease(fn ->
        SubscriptionStore.refresh(store, record, worker, secret, ttl, outcome, snapshot)
      end)

  @doc """
  Removes the caller's matching lease for an `events/unsubscribe` payload.

  Ownership is sufficient for cleanup after event access or callback consent
  has been withdrawn. The returned record lets the caller close its source.
  If the worker's shutdown cannot be confirmed, the internal error keeps
  the removed record in its cause as `{reason, record}` for source cleanup.
  If the worker is an abandoned replacement, the cause also includes that
  worker's PID as `{reason, record, worker_pid}`.
  """
  @spec unsubscribe(t(), map(), Context.t()) :: {:ok, Record.t()} | {:error, Error.t()}
  def unsubscribe(%__MODULE__{} = admission, params, %Context{} = context) do
    with_unsubscribe(admission, params, context, &remove_lease/2)
  end

  @doc false
  def with_unsubscribe(%__MODULE__{} = admission, params, %Context{} = context, admitted) do
    with {:ok, key} <- scoped_key(admission, params, context) do
      admitted.(admission.store, key)
    end
  end

  @doc false
  def fetch_lease(store, key) do
    case store_call(fn -> SubscriptionStore.get(store, key) end) do
      {:ok, %Record{routed?: true}} = result -> result
      {:error, %Error{}} = error -> error
      _missing -> unknown_subscription()
    end
  end

  @doc false
  def remove_lease(store, key), do: delete_lease(fn -> SubscriptionStore.delete(store, key) end)

  @doc false
  def remove_route_lease(store, record, outcome) do
    delete_result(
      store_call(fn -> SubscriptionStore.delete_for_route(store, record, outcome) end)
    )
  end

  @doc false
  def finish_route_removal(worker) do
    case SubscriptionStore.await_worker(worker) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, Error.internal("Events webhook worker shutdown could not be confirmed", reason)}
    end
  end

  defp delete_lease(delete), do: delete_result(store_call(delete))

  defp delete_result(result) do
    case result do
      {:ok, _removed} = deleted ->
        deleted

      :not_found ->
        unknown_subscription()

      {:error, reason, %Record{} = record} ->
        {:error,
         Error.internal("Events webhook worker shutdown could not be confirmed", {reason, record})}

      {:error, reason, %Record{} = record, worker} ->
        {:error,
         Error.internal(
           "Events webhook worker shutdown could not be confirmed",
           {reason, record, worker}
         )}

      {:error, :activation_expired} ->
        {:error, Error.internal("Events webhook subscription unavailable")}

      {:error, %Error{}} = error ->
        error
    end
  end

  defp allowlist_entry?({principal, url}), do: SubscriptionKey.valid_scope?(principal, url)

  defp allowlist_entry?(_entry), do: false

  defp subscription_params(%{"delivery" => %{"mode" => "webhook", "secret" => secret}} = params) do
    ttl = Map.get(params, "ttlMs")

    if Request.valid?(params) and Message.valid_secret?(secret) and
         (is_nil(ttl) or Request.whole_number?(ttl, 0)) do
      {:ok, secret, if(is_nil(ttl), do: nil, else: trunc(ttl))}
    else
      invalid_params()
    end
  end

  defp subscription_params(_params), do: invalid_params()

  defp scoped_key(admission, %{"name" => name, "delivery" => %{"url" => url}} = params, context)
       when not is_map_key(params, "id") do
    principal = admission.get_principal.(context)

    if valid_text?(principal) do
      case SubscriptionKey.new(principal, url, name, Map.get(params, "arguments", %{})) do
        {:ok, _key} = key -> key
        {:error, _reason} -> invalid_params()
      end
    else
      forbidden()
    end
  end

  defp scoped_key(_admission, _params, _context), do: invalid_params()

  defp authorize(admission, key, context) do
    case admission.authorize.(key.name, key.arguments, context) do
      :ok -> :ok
      :forbidden -> forbidden()
      {:error, %Error{}} = error -> error
      _invalid -> {:error, Error.internal("Invalid Events webhook authorization result")}
    end
  end

  defp verify_callback(admission, key) do
    if MapSet.member?(admission.allowlist, {key.principal, key.url}) do
      :ok
    else
      extension_error(-32_027, "Events webhook callback verification failed", %{
        "reason" => "challenge_failed"
      })
    end
  end

  defp persist_lease(put) do
    case store_call(put) do
      {:ok, _result} = success ->
        success

      {:ok, _action, _record} = success ->
        success

      {:error, :event_closed} ->
        {:error, Catalog.not_found_error()}

      {:error, :subscription_limit} ->
        extension_error(-32_025, "Events webhook subscription limit reached", %{
          "limit" => "subscriptions"
        })

      {:error, %Error{}} = error ->
        error

      {:error, reason} when reason in [:store_unavailable, :write_outcome_unknown] ->
        {:error, Error.internal(store_error_message(reason))}

      {:error, reason}
      when reason in [
             :activation_expired,
             :activation_pending,
             :remote_activation,
             :manual_lease,
             :routed_lease
           ] ->
        {:error, Error.internal("Events webhook activation unavailable")}

      {:error, _reason} ->
        invalid_params()
    end
  end

  defp store_error_message(:store_unavailable),
    do: "Events webhook subscription store is unavailable"

  defp store_error_message(:write_outcome_unknown),
    do: "Events webhook subscription write could not be confirmed"

  @doc false
  def store_call(call) do
    call.()
  catch
    :exit, {_reason, {GenServer, :call, _args}} ->
      {:error, Error.internal("Events webhook subscription store unavailable")}
  end

  defp unknown_subscription,
    do: extension_error(-32_023, "Unknown Events subscription", %{"kind" => "subscription"})

  defp invalid_params, do: {:error, Error.invalid_params("Invalid Events webhook parameters")}

  defp extension_error(code, message, data),
    do: {:error, %Error{code: code, message: message, kind: :extension, data: data}}

  defp forbidden,
    do: {:error, Error.authorization(-32_024, "Events webhook subscription forbidden")}

  defp valid_text?(value),
    do: is_binary(value) and byte_size(value) > 0 and String.valid?(value)
end
