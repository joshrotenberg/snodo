defmodule Snodo.Extensions.Events.Webhook.SubscriptionStore do
  @moduledoc """
  Stores verified webhook subscriptions with finite leases in memory.

  The application authenticates the principal, authorizes the event, and
  verifies the callback before calling `put_verified/4`. The store serializes
  creation, refresh, secret rotation, and deletion for concurrent callers.
  Rebuild subscriptions on client refresh after a process restart.
  """

  use GenServer

  alias Snodo.Extensions.Events.Webhook.{Message, SubscriptionKey}

  @default_limit 1024
  @min_ttl_ms 60_000
  @max_ttl_ms 3_600_000
  @rotation_ms 300_000
  @sweep_ms 60_000

  defmodule Scope do
    @moduledoc false
    @derive {Inspect, only: [:id]}
    @enforce_keys [:id, :principal, :url, :name]
    defstruct [:id, :principal, :url, :name]
  end

  defmodule Record do
    @moduledoc "A leased subscription, with signing secrets omitted from inspection."

    @derive {Inspect, only: [:key, :refresh_before]}
    @enforce_keys [:key, :secret]
    defstruct [:key, :secret, :previous_secret, :refresh_before, :deadline, :lease]

    @type t :: %__MODULE__{
            key: SubscriptionKey.t(),
            secret: String.t(),
            previous_secret: {String.t(), integer()} | nil,
            refresh_before: DateTime.t(),
            deadline: integer(),
            lease: reference()
          }
  end

  @doc """
  Starts a supervised store. `:limit` is the maximum number of live
  subscriptions and defaults to 1,024. `:name` registers the process.
  The optional `:clock` returns monotonic and Unix milliseconds.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {server_opts, store_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, store_opts, server_opts)
  end

  @doc """
  Creates or refreshes a subscription for an already verified callback.

  Nil and omitted TTLs grant one hour. Nonnegative suggestions are clamped
  to one minute through one hour. A changed secret retains the immediately
  previous secret for five minutes or until the subscription expires.
  Returns `{:error, :subscription_limit}` when admitting a new subscription
  at capacity. Refreshes reuse their existing slot.
  """
  @spec put_verified(GenServer.server(), SubscriptionKey.t(), String.t(), non_neg_integer() | nil) ::
          {:ok, :created | :refreshed, Record.t()}
          | {:error, :invalid_secret | :invalid_ttl | :subscription_limit}
  def put_verified(store, %SubscriptionKey{} = key, secret, ttl_ms \\ nil) do
    with {:ok, ttl} <- grant_ttl(ttl_ms),
         true <- Message.valid_secret?(secret) do
      GenServer.call(store, {:put, %Record{key: key, secret: :binary.copy(secret)}, ttl})
    else
      false -> {:error, :invalid_secret}
      {:error, _reason} = error -> error
    end
  end

  @doc "Returns the live subscription for a key derived from the authenticated principal."
  @spec get(GenServer.server(), SubscriptionKey.t()) :: {:ok, Record.t()} | :not_found
  def get(store, %SubscriptionKey{} = key), do: GenServer.call(store, {:get, scope(key)})

  @doc "Removes a live subscription for the supplied key and returns its record."
  @spec delete(GenServer.server(), SubscriptionKey.t()) :: {:ok, Record.t()} | :not_found
  def delete(store, %SubscriptionKey{} = key), do: GenServer.call(store, {:delete, scope(key)})

  @doc """
  Signs an attempt for a live subscription and a message with its ID.

  Pass the record held when the delivery was queued. A refresh keeps the
  same lease and signing uses its latest secrets. An expired, deleted, or
  replaced lease returns `:not_found`.
  """
  @spec sign(GenServer.server(), Record.t(), Message.t()) ::
          {:ok, Message.attempt()}
          | :not_found
          | {:error, :invalid_subscription_id | :invalid_secret | :invalid_timestamp}
  def sign(
        store,
        %Record{key: %SubscriptionKey{id: id} = key, lease: lease},
        %Message{subscription_id: id} = message
      ),
      do: GenServer.call(store, {:sign, scope(key), lease, message})

  def sign(_store, %Record{}, %Message{}), do: {:error, :invalid_subscription_id}

  @impl true
  def init(opts) do
    limit = Keyword.get(opts, :limit, @default_limit)
    clock = Keyword.get(opts, :clock, &system_clock/0)

    if is_integer(limit) and limit > 0 and is_function(clock, 0) do
      schedule_sweep()
      {:ok, %{entries: %{}, limit: limit, clock: clock}}
    else
      {:stop, :invalid_options}
    end
  end

  @impl true
  def handle_call({:put, %Record{key: key} = record, ttl}, _from, state) do
    {now, wall_time} = state.clock.()
    {current, entries} = current(state.entries, scope(key), now)
    state = %{state | entries: entries}

    record = %{
      record
      | deadline: now + ttl,
        refresh_before: DateTime.from_unix!(wall_time + ttl, :millisecond)
    }

    case current do
      %Record{} = existing ->
        record = %{
          record
          | key: existing.key,
            lease: existing.lease,
            previous_secret: previous_secret(existing, record.secret, now)
        }

        save(state, :refreshed, record)

      nil ->
        admit(state, record, now)
    end
  end

  def handle_call({action, id}, _from, state) when action in [:get, :delete] do
    {now, _wall_time} = state.clock.()
    {record, entries} = current(state.entries, id, now)
    entries = if action == :delete, do: Map.delete(entries, id), else: entries
    reply = if is_nil(record), do: :not_found, else: {:ok, record}
    {:reply, reply, %{state | entries: entries}}
  end

  def handle_call({:sign, scope, lease, message}, _from, state) do
    {now, _wall_time} = state.clock.()
    {record, entries} = current(state.entries, scope, now)
    reply = sign_attempt(record, lease, message)
    {:reply, reply, %{state | entries: entries}}
  end

  @impl true
  def handle_info(:sweep, state) do
    {now, _wall_time} = state.clock.()
    schedule_sweep()
    {:noreply, %{state | entries: sweep(state.entries, now)}}
  end

  defp admit(state, record, now) do
    entries =
      if map_size(state.entries) >= state.limit,
        do: sweep(state.entries, now),
        else: state.entries

    state = %{state | entries: entries}

    if map_size(entries) >= state.limit,
      do: {:reply, {:error, :subscription_limit}, state},
      else: save(state, :created, %{record | lease: make_ref()})
  end

  defp save(state, action, %Record{key: key} = record) do
    entries = Map.put(state.entries, scope(key), record)
    {:reply, {:ok, action, record}, %{state | entries: entries}}
  end

  defp scope(%SubscriptionKey{} = key) do
    %Scope{id: key.id, principal: key.principal, url: key.url, name: key.name}
  end

  defp sign_attempt(
         %Record{lease: lease, previous_secret: {previous, _deadline}} = record,
         lease,
         message
       ),
       do: Message.sign(message, record.secret, previous_secret: previous)

  defp sign_attempt(%Record{lease: lease, previous_secret: nil} = record, lease, message),
    do: Message.sign(message, record.secret)

  defp sign_attempt(_missing_or_replaced, _lease, _message), do: :not_found

  defp current(entries, id, now) do
    case Map.get(entries, id) do
      %Record{deadline: deadline} = record when deadline > now ->
        live = drop_previous_secret(record, now)
        {live, Map.put(entries, id, live)}

      _missing_or_expired ->
        {nil, Map.delete(entries, id)}
    end
  end

  defp sweep(entries, now) do
    for {id, record} <- entries, record.deadline > now, into: %{} do
      {id, drop_previous_secret(record, now)}
    end
  end

  defp drop_previous_secret(%Record{previous_secret: {_secret, deadline}} = record, now)
       when deadline <= now,
       do: %{record | previous_secret: nil}

  defp drop_previous_secret(record, _now), do: record

  defp previous_secret(%Record{secret: secret, previous_secret: previous}, secret, _now),
    do: previous

  defp previous_secret(%Record{secret: previous}, _secret, now),
    do: {previous, now + @rotation_ms}

  defp grant_ttl(nil), do: {:ok, @max_ttl_ms}

  defp grant_ttl(ttl) when is_integer(ttl) and ttl >= 0,
    do: {:ok, min(max(ttl, @min_ttl_ms), @max_ttl_ms)}

  defp grant_ttl(_ttl), do: {:error, :invalid_ttl}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)

  defp system_clock do
    {System.monotonic_time(:millisecond), System.system_time(:millisecond)}
  end
end
