defmodule Snodo.Extensions.Events.Webhook.SubscriptionStore do
  @moduledoc """
  Stores verified webhook subscriptions with finite leases in memory.

  The application authenticates the principal, authorizes the event, and
  verifies the callback before calling `put_verified/4`. The store serializes
  creation, refresh, secret rotation, and deletion for concurrent callers.
  Rebuild subscriptions on client refresh after a process restart.
  """

  use GenServer

  alias Snodo.Cancellation
  alias Snodo.Extensions.Events.Webhook.{Message, RouteOutcome, SubscriptionKey}

  @default_limit 1024
  @min_ttl_ms 60_000
  @max_ttl_ms 3_600_000
  @rotation_ms 300_000
  @sweep_ms 60_000
  @worker_shutdown_ms 5_000
  @route_commit_ms 5_000
  @max_event_name_bytes 16 * 1024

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
    defstruct [
      :key,
      :secret,
      :previous_secret,
      :refresh_before,
      :deadline,
      :lease,
      :retirement,
      routed?: false
    ]

    @type t :: %__MODULE__{
            key: SubscriptionKey.t(),
            secret: String.t(),
            previous_secret: {String.t(), integer()} | nil,
            refresh_before: DateTime.t(),
            deadline: integer(),
            lease: reference(),
            retirement: Cancellation.t() | nil,
            routed?: boolean()
          }
  end

  @doc """
  Starts a supervised store. `:limit` sets the number of subscription slots
  and defaults to 1,024. `:name` registers the process.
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
  at capacity. Refreshes reuse their existing slot. A lease reserved by the
  Events request routes returns `{:error, :routed_lease}`.
  """
  @spec put_verified(GenServer.server(), SubscriptionKey.t(), String.t(), non_neg_integer() | nil) ::
          {:ok, :created | :refreshed, Record.t()}
          | {:error,
             :invalid_secret | :invalid_ttl | :subscription_limit | :routed_lease | :event_closed}
  def put_verified(store, %SubscriptionKey{} = key, secret, ttl_ms \\ nil) do
    put(store, key, secret, ttl_ms, :immediate)
  end

  @doc """
  Opens or closes admission for a webhook event name on this store's node.

  A closed name refuses new lease reservations, activations, and refreshes.
  Applications can close admission before removing a catalog entry and
  ending its existing subscriptions. Names start open when the store starts.

  A name must be nonempty UTF-8 and fit within 16 KiB. Up to the configured
  subscription limit of names can be closed at a time. This bound is separate
  from the live lease count. Repeating a setting is idempotent.
  An unavailable store, an update timeout, or a caller on a different node
  returns `{:error, :store_unavailable}`.
  """
  @spec set_event_admission(GenServer.server(), String.t(), :open | :closed) ::
          :ok | {:error, :invalid_event_admission | :event_admission_limit | :store_unavailable}
  def set_event_admission(store, name, status)
      when is_binary(name) and byte_size(name) in 1..@max_event_name_bytes and
             status in [:open, :closed] do
    if String.valid?(name),
      do: update_event_admission(store, :binary.copy(name), status),
      else: {:error, :invalid_event_admission}
  end

  def set_event_admission(_store, _name, _status), do: {:error, :invalid_event_admission}

  defp update_event_admission(store, name, status) do
    outcome = RouteOutcome.new(@route_commit_ms)

    try do
      result =
        GenServer.call(store, {:set_event_admission, name, status, outcome}, @route_commit_ms)

      RouteOutcome.resolve(outcome, result)
    rescue
      ArgumentError ->
        RouteOutcome.resolve(outcome, {:error, :store_unavailable})
    catch
      :exit, {_reason, {GenServer, :call, _args}} ->
        RouteOutcome.resolve(outcome, {:error, :store_unavailable})
    after
      RouteOutcome.close(outcome)
    end
  end

  @doc false
  def reserve(store, key, secret, ttl_ms, deadline \\ route_deadline())

  def reserve(store, %SubscriptionKey{} = key, secret, ttl_ms, %RouteOutcome{} = outcome) do
    put(store, key, secret, ttl_ms, {:reserve, min(outcome.deadline, route_deadline()), outcome})
  end

  def reserve(store, %SubscriptionKey{} = key, secret, ttl_ms, deadline) do
    put(store, key, secret, ttl_ms, {:reserve, min(deadline, route_deadline())})
  end

  defp put(store, key, secret, ttl_ms, mode) do
    with {:ok, ttl} <- grant_ttl(ttl_ms),
         true <- Message.valid_secret?(secret) do
      timeout = if mode == :immediate, do: 5_000, else: :infinity

      GenServer.call(
        store,
        {:put, %Record{key: key, secret: :binary.copy(secret)}, ttl, mode},
        timeout
      )
    else
      false -> {:error, :invalid_secret}
      {:error, _reason} = error -> error
    end
  end

  @doc false
  def refresh(store, %Record{key: key, lease: lease}, worker, secret, ttl_ms, outcome, snapshot) do
    with {:ok, ttl} <- grant_ttl(ttl_ms),
         true <- Message.valid_secret?(secret) do
      deadline = min(outcome.deadline, route_deadline())

      request =
        {:refresh, scope(key), lease, worker, :binary.copy(secret), ttl, deadline, outcome,
         snapshot}

      GenServer.call(store, request, :infinity)
    else
      false -> {:error, :invalid_secret}
      {:error, _reason} = error -> error
    end
  end

  @doc "Returns the live subscription for a key derived from the authenticated principal."
  @spec get(GenServer.server(), SubscriptionKey.t()) :: {:ok, Record.t()} | :not_found
  def get(store, %SubscriptionKey{} = key), do: GenServer.call(store, {:get, scope(key)})

  @doc """
  Removes a live subscription and waits for its worker to stop.

  When shutdown cannot be confirmed, returns
  `{:error, reason, removed_record}` for source cleanup. The reason is
  `:worker_shutdown_timeout` after five seconds or
  `:worker_shutdown_unconfirmed` when the worker's node disconnects.
  If the worker is an abandoned replacement, the error also includes
  that worker's PID as `{:error, reason, removed_record, worker_pid}`.
  """
  @spec delete(GenServer.server(), SubscriptionKey.t()) ::
          {:ok, Record.t()}
          | :not_found
          | {:error, :worker_shutdown_timeout | :worker_shutdown_unconfirmed, Record.t()}
          | {:error, :worker_shutdown_timeout | :worker_shutdown_unconfirmed, Record.t(), pid()}
  def delete(store, %SubscriptionKey{} = key) do
    delete_current(store, {:delete, scope(key)})
  end

  @doc false
  def delete_lease(store, %Record{key: key, lease: lease}) do
    delete_current(store, {:delete_lease, scope(key), lease})
  end

  @doc false
  def sign_and_retire(store, %Record{key: key, lease: lease}, %Message{} = message),
    do: sign_and_retire(store, key, lease, message)

  def sign_and_retire(store, %SubscriptionKey{} = key, %Message{} = message),
    do: sign_and_retire(store, key, :current, message)

  defp sign_and_retire(
         store,
         %SubscriptionKey{id: id} = key,
         lease,
         %Message{subscription_id: id} = message
       ) do
    outcome = RouteOutcome.new(@route_commit_ms)

    try do
      GenServer.call(
        store,
        {:sign_and_retire, scope(key), lease, message, outcome},
        @route_commit_ms
      )
    rescue
      ArgumentError -> retirement_failure(outcome)
    catch
      :exit, {_reason, {GenServer, :call, _args}} -> retirement_failure(outcome)
    after
      RouteOutcome.close(outcome)
    end
  end

  defp sign_and_retire(_store, %SubscriptionKey{}, _lease, %Message{}),
    do: {:error, :invalid_subscription_id}

  defp retirement_failure(outcome) do
    case RouteOutcome.resolve(outcome, {:error, :store_unavailable}) do
      :retired -> {:error, :notice_unavailable}
      error -> error
    end
  end

  @doc false
  def abort_activation(store, %Record{key: key, lease: lease}) do
    delete_current(store, {:abort_activation, scope(key), lease})
  end

  @doc false
  def abort_activation(store, %Record{key: key, lease: lease}, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, record, owner, closing?} <-
           GenServer.call(store, {:abort_activation, scope(key), lease}, timeout) do
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)
      finish_removal(record, owner, closing?, remaining)
    end
  end

  @doc false
  @spec revoke_worker_lease(GenServer.server(), Record.t()) :: :ok | :not_found
  def revoke_worker_lease(store, %Record{key: key, lease: lease}) do
    GenServer.call(store, {:revoke_worker_lease, scope(key), lease}, :infinity)
  end

  @doc false
  def delete_for_route(store, %Record{key: key, lease: lease}, outcome) do
    deadline = min(outcome.deadline, route_deadline())
    GenServer.call(store, {:delete_for_route, scope(key), lease, deadline, outcome}, :infinity)
  end

  @doc false
  def worker(store, %Record{key: key, lease: lease}),
    do: GenServer.call(store, {:worker, scope(key), lease})

  @doc false
  def event_admission(store, name, timeout) do
    GenServer.call(store, {:event_admission, name}, timeout)
  rescue
    ArgumentError -> :unavailable
  end

  @doc false
  @spec retired?(Record.t()) :: boolean()
  def retired?(%Record{} = record) do
    case Cancellation.normalize(Map.get(record, :retirement)) do
      {:ok, marker} -> Cancellation.cancelled?(marker)
      :error -> false
    end
  end

  @doc false
  def commit_activation(store, %Record{key: key, lease: lease}, outcome, cursor, truncated?) do
    deadline = min(outcome.deadline, route_deadline())
    request = {:commit_activation, scope(key), lease, deadline, outcome, cursor, truncated?}
    GenServer.call(store, request, :infinity)
  end

  defp delete_current(store, message) do
    with {:ok, record, owner, closing?} <- GenServer.call(store, message) do
      finish_removal(record, owner, closing?, @worker_shutdown_ms)
    end
  end

  defp finish_removal(record, owner, closing?, timeout) do
    case {await_worker(owner, timeout), closing?} do
      {:ok, _closing?} -> {:ok, record}
      {{:error, reason}, true} -> {:error, reason, record, owner}
      {{:error, reason}, false} -> {:error, reason, record}
    end
  end

  @doc """
  Signs an attempt for a live subscription and a message with its ID.

  Pass the record held when the delivery was queued. A refresh with a
  live worker keeps the same lease reference and uses its latest secrets.
  A replacement worker gets a new reference. An expired, deleted, or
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

  @doc false
  @spec attach(GenServer.server(), Record.t()) ::
          {:ok, pid(), boolean()} | :not_found | {:error, :lease_in_use | :remote_worker}
  def attach(store, %Record{key: key, lease: lease}),
    do: GenServer.call(store, {:attach, scope(key), lease})

  @impl true
  def init(opts) do
    limit = Keyword.get(opts, :limit, @default_limit)
    clock = Keyword.get(opts, :clock, &system_clock/0)

    if is_integer(limit) and limit > 0 and is_function(clock, 0) do
      schedule_sweep()

      {:ok,
       %{
         entries: %{},
         watchers: %{},
         pending: %{},
         closed_events: MapSet.new(),
         limit: limit,
         clock: clock
       }}
    else
      {:stop, :invalid_options}
    end
  end

  @impl true
  def handle_call({:set_event_admission, name, status, outcome}, {owner, _tag}, state) do
    with true <- route_current?(outcome.deadline, owner),
         {:ok, closed_events} <- updated_event_admission(state, name, status),
         true <- RouteOutcome.commit(outcome, :ok) do
      {:reply, :ok, Map.put(state, :closed_events, closed_events)}
    else
      {:error, _reason} = error -> {:reply, error, state}
      false -> {:reply, {:error, :store_unavailable}, state}
    end
  end

  def handle_call({:event_admission, name}, _from, state) do
    status = if MapSet.member?(closed_events(state), name), do: :closed, else: :open
    {:reply, status, state}
  end

  def handle_call({:put, record, ttl, {:reserve, deadline, outcome}}, from, state) do
    {:put, record, ttl, {:reserve, deadline}}
    |> handle_call(from, state)
    |> track_reservation(outcome)
  end

  def handle_call({:put, _record, _ttl, {:reserve, _deadline}}, {owner, _tag}, state)
      when node(owner) != node(),
      do: {:reply, {:error, :remote_activation}, state}

  def handle_call({:put, %Record{key: key} = record, ttl, mode}, {owner, _tag}, state) do
    {now, wall_time} = state.clock.()
    id = scope(key)
    {current, state} = current(state, id, now)

    with :ok <- check_event_admission(state, key.name),
         :ok <- check_reservation(state, id, mode, owner, current) do
      routed? = match?({:reserve, _deadline}, mode)
      worker = if routed?, do: live_worker(state, id)

      if is_pid(worker) do
        {:reply, {:ok, worker, current}, state}
      else
        record = Map.put_new(record, :retirement, nil)
        record = grant(%{record | routed?: routed?}, ttl, now, wall_time)

        state
        |> prepare_lease(current, record, now, mode)
        |> reserve_activation(mode, id, owner, current)
      end
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:refresh, id, lease, worker, secret, ttl, deadline, outcome, {cursor, delivery_status}},
        {owner, _tag},
        state
      ) do
    {now, wall_time} = state.clock.()
    {current, state} = current(state, id, now)

    with :ok <- check_event_admission(state, id.name),
         true <- route_current?(deadline, owner),
         %Record{lease: ^lease} <- current,
         ^worker <- live_worker(state, id),
         record = grant(%{current | secret: secret}, ttl, now, wall_time),
         result = subscription_reply(record, cursor, false, delivery_status),
         true <- RouteOutcome.commit(outcome, result) do
      {:reply, {:ok, :refreshed, _record}, state} = save_lease(state, current, record, now)
      {:reply, result, state}
    else
      {:error, :event_closed} = error -> {:reply, error, state}
      _stale -> {:reply, {:error, :activation_expired}, state}
    end
  end

  def handle_call({:get, id}, _from, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)
    reply = if is_nil(record), do: :not_found, else: {:ok, record}
    {:reply, reply, state}
  end

  def handle_call({:delete, id}, _from, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)
    delete_entry(state, id, record)
  end

  def handle_call({:delete_lease, id, lease}, _from, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)

    case record do
      %Record{lease: ^lease} -> delete_entry(state, id, record)
      _other -> {:reply, :not_found, state}
    end
  end

  def handle_call({:sign_and_retire, id, lease, message, outcome}, {caller, _tag}, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)

    with true <- route_current?(outcome.deadline, caller),
         :ok <- require_closed_admission(state, id.name),
         {:ok, previous} <- retirement_record(record, Map.get(state.pending, id), lease, now),
         {:ok, notice} <- retirement_notice(previous, message),
         true <- route_current?(outcome.deadline, caller),
         true <- RouteOutcome.commit(outcome, :retired) do
      worker = Map.get(state.watchers, id, %{})[:owner]
      mark_retired(record)
      mark_retired(previous)
      {nil, state} = state |> clear_activation(id) |> close_worker(id) |> drop_grant(id)
      {:reply, {:ok, notice, worker}, state}
    else
      false -> {:reply, {:error, :store_unavailable}, state}
      failure -> {:reply, failure, state}
    end
  end

  def handle_call({:abort_activation, id, lease}, {owner, _tag}, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)

    with %Record{lease: ^lease} <- record,
         %{owner: ^owner} <- Map.get(state.pending, id) do
      worker = Map.get(state.watchers, id, %{})[:owner]

      if MapSet.member?(closed_events(state), id.name), do: mark_retired(record)

      {_previous, state} = rollback_activation(state, id, now)
      {:reply, {:ok, record, worker, false}, state}
    else
      _missing -> {:reply, :not_found, state}
    end
  end

  def handle_call({:revoke_worker_lease, id, lease}, {owner, _tag}, state) do
    case Map.get(state.watchers, id) do
      %{closing?: true} -> {:reply, :not_found, state}
      %{owner: ^owner, lease: ^lease} -> {:reply, :ok, remove(state, id)}
      _missing_or_replaced -> {:reply, :not_found, state}
    end
  end

  def handle_call({:delete_for_route, id, lease, deadline, outcome}, {owner, _tag}, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)

    with %Record{lease: ^lease, routed?: true} <- record,
         true <- route_current?(deadline, owner),
         result = {:ok, Map.get(state.watchers, id, %{})[:owner]},
         true <- RouteOutcome.commit(outcome, result) do
      {nil, state} = drop_grant(state, id)
      {:reply, result, state}
    else
      false -> {:reply, {:error, :activation_expired}, state}
      _missing -> {:reply, :not_found, state}
    end
  end

  def handle_call({:worker, id, lease}, _from, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)

    with %Record{lease: ^lease} <- record,
         owner when is_pid(owner) <- live_worker(state, id) do
      {:reply, {:ok, owner}, state}
    else
      _missing -> {:reply, :not_found, state}
    end
  end

  def handle_call(
        {:commit_activation, id, lease, deadline, outcome, cursor, truncated?},
        {owner, _tag},
        state
      ) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, id, now)

    with :ok <- check_event_admission(state, id.name),
         true <- route_current?(deadline, owner),
         %Record{lease: ^lease} <- record,
         %{owner: ^owner} <- Map.get(state.pending, id),
         worker when is_pid(worker) <- live_worker(state, id),
         result = subscription_reply(record, cursor, truncated?),
         true <- RouteOutcome.commit(outcome, result) do
      send(worker, {:snodo_webhook_lease_active, self(), lease})
      {:reply, result, clear_activation(state, id)}
    else
      {:error, :event_closed} = error -> {:reply, error, state}
      _missing -> {:reply, :not_found, state}
    end
  end

  def handle_call({:sign, scope, lease, message}, _from, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, scope, now)

    reply =
      if Map.has_key?(state.pending, scope),
        do: :not_found,
        else: sign_attempt(record, lease, message)

    {:reply, reply, state}
  end

  def handle_call({:attach, _scope, _lease}, {owner, _tag}, state) when node(owner) != node(),
    do: {:reply, {:error, :remote_worker}, state}

  def handle_call({:attach, scope, lease}, {owner, _tag}, state) do
    {now, _wall_time} = state.clock.()
    {record, state} = current(state, scope, now)

    case record do
      %Record{lease: ^lease, deadline: deadline} ->
        attach_owner(state, scope, lease, owner, deadline - now)

      _missing_or_replaced ->
        {:reply, :not_found, state}
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    {now, _wall_time} = state.clock.()
    schedule_sweep()
    {:noreply, sweep(state, now)}
  end

  def handle_info({:timeout, timer, {:lease, scope}}, state) do
    case Map.get(state.watchers, scope) do
      %{closing?: true} ->
        {:noreply, state}

      %{timer: ^timer} ->
        {now, _wall_time} = state.clock.()
        {record, state} = current(state, scope, now)
        {:noreply, arm(state, scope, record, now)}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.watchers, fn {_scope, watcher} -> watcher.monitor == monitor end) do
      {scope, watcher} ->
        cancel_watch(watcher)
        state = %{state | watchers: Map.delete(state.watchers, scope)}

        case Map.get(state.entries, scope) do
          :closing -> {:noreply, remove(state, scope)}
          _record -> {:noreply, state}
        end

      nil ->
        {:noreply, cancel_activation(state, monitor)}
    end
  end

  defp subscription_reply(record, cursor, truncated?, delivery_status \\ nil),
    do: {:ok, {record.key.id, record.refresh_before, cursor, truncated?, delivery_status}}

  defp grant(record, ttl, now, wall_time) do
    %{
      record
      | deadline: now + ttl,
        refresh_before: DateTime.from_unix!(wall_time + ttl, :millisecond)
    }
  end

  defp prepare_lease(state, %Record{} = existing, record, now, {:reserve, _deadline}) do
    # A replacement worker needs its own reference so an abandoned opener
    # cannot attach to the restored grant or a later activation.
    record = refreshed_record(existing, record, now)
    state = remove(state, scope(existing.key))
    save(state, :refreshed, new_generation(record), now)
  end

  defp prepare_lease(state, current, record, now, _mode),
    do: save_lease(state, current, record, now)

  defp save_lease(state, %Record{} = existing, record, now),
    do: save(state, :refreshed, refreshed_record(existing, record, now), now)

  defp save_lease(state, nil, record, now), do: admit(state, record, now)

  defp refreshed_record(existing, record, now) do
    %{
      record
      | key: existing.key,
        lease: existing.lease,
        retirement: Map.get(existing, :retirement),
        routed?: existing.routed?,
        previous_secret: previous_secret(existing, record.secret, now)
    }
  end

  defp updated_event_admission(state, name, :open),
    do: {:ok, MapSet.delete(closed_events(state), name)}

  defp updated_event_admission(state, name, :closed) do
    closed = closed_events(state)

    if MapSet.member?(closed, name) or MapSet.size(closed) < state.limit do
      {:ok, MapSet.put(closed, name)}
    else
      {:error, :event_admission_limit}
    end
  end

  # A running store can predate the admission setting after a code upgrade.
  defp closed_events(%{closed_events: closed}), do: closed
  defp closed_events(_state), do: MapSet.new()

  defp require_closed_admission(state, name) do
    if MapSet.member?(closed_events(state), name), do: :ok, else: {:error, :event_open}
  end

  defp check_event_admission(state, name) do
    if MapSet.member?(closed_events(state), name), do: {:error, :event_closed}, else: :ok
  end

  defp check_reservation(_state, _id, :immediate, _owner, %Record{routed?: true}),
    do: {:error, :routed_lease}

  defp check_reservation(state, id, :immediate, _owner, _current) do
    if closing_worker?(state, id), do: {:error, :routed_lease}, else: :ok
  end

  defp check_reservation(state, id, {:reserve, deadline}, owner, current) do
    cond do
      not route_current?(deadline, owner) ->
        {:error, :activation_expired}

      Map.has_key?(state.pending, id) or closing_worker?(state, id) ->
        {:error, :activation_pending}

      match?(%Record{routed?: false}, current) ->
        {:error, :manual_lease}

      true ->
        :ok
    end
  end

  # The store decides before mutating. A caller-side timeout could return an
  # error while its queued request still activates or refreshes a subscription.
  defp route_deadline, do: System.monotonic_time(:millisecond) + @route_commit_ms

  defp route_current?(deadline, owner),
    do:
      node(owner) == node() and System.monotonic_time(:millisecond) < deadline and
        Process.alive?(owner)

  defp track_reservation({:reply, {:ok, _worker, record}, _state} = reply, outcome) do
    RouteOutcome.track_retirement(outcome, Map.get(record, :retirement))
    reply
  end

  defp track_reservation(reply, _outcome), do: reply

  defp reserve_activation(
         {:reply, {:ok, _action, record}, state},
         {:reserve, _deadline},
         id,
         owner,
         previous
       ) do
    activation = %{owner: owner, monitor: Process.monitor(owner), previous: previous}
    pending = Map.put(state.pending, id, activation)
    {:reply, {:ok, nil, record}, %{state | pending: pending}}
  end

  defp reserve_activation(reply, _mode, _id, _owner, _previous), do: reply

  defp cancel_activation(state, monitor) do
    case Enum.find(state.pending, fn {_id, activation} -> activation.monitor == monitor end) do
      {id, _activation} ->
        {now, _wall_time} = state.clock.()
        {_previous, state} = rollback_activation(state, id, now)
        state

      nil ->
        state
    end
  end

  defp rollback_activation(state, id, now) do
    case Map.get(state.pending, id, %{})[:previous] do
      %Record{} = previous ->
        state = state |> clear_activation(id) |> close_worker(id)
        restore_grant(state, id, previous, now)

      nil ->
        {nil, remove(state, id)}
    end
  end

  defp restore_grant(state, id, %Record{deadline: deadline} = record, now) when deadline > now do
    live = record |> ensure_retirement_marker() |> drop_previous_secret(now)
    {live, %{state | entries: Map.put(state.entries, id, live)}}
  end

  defp restore_grant(state, id, _expired, _now), do: drop_grant(state, id)

  defp drop_grant(state, id) do
    if closing_worker?(state, id) do
      # Reserve the slot until the abandoned worker releases its resources.
      {nil, %{state | entries: Map.put(state.entries, id, :closing)}}
    else
      {nil, remove(state, id)}
    end
  end

  # Explicit deletion of the restored grant still needs to wait for the
  # replacement worker's shutdown. Its reference cannot serve the grant.
  defp close_worker(state, id) do
    case Map.get(state.watchers, id) do
      nil ->
        state

      watcher ->
        Process.cancel_timer(watcher.timer)
        notify_close(watcher)
        watcher = Map.put(watcher, :closing?, true)
        %{state | watchers: Map.put(state.watchers, id, watcher)}
    end
  end

  defp clear_activation(state, id) do
    {activation, pending} = Map.pop(state.pending, id)
    if activation, do: Process.demonitor(activation.monitor, [:flush])
    %{state | pending: pending}
  end

  defp closing_worker?(state, id) do
    case Map.get(state.watchers, id) do
      %{closing?: true, owner: owner} -> Process.alive?(owner)
      _available -> false
    end
  end

  defp live_worker(state, id) do
    case Map.get(state.watchers, id) do
      %{closing?: true} -> nil
      %{owner: owner} -> if Process.alive?(owner), do: owner
      nil -> nil
    end
  end

  defp admit(state, record, now) do
    state =
      if map_size(state.entries) >= state.limit,
        do: sweep(state, now),
        else: state

    if map_size(state.entries) >= state.limit,
      do: {:reply, {:error, :subscription_limit}, state},
      else: save(state, :created, new_generation(record), now)
  end

  defp save(state, action, %Record{key: key} = record, now) do
    scope = scope(key)
    entries = Map.put(state.entries, scope, record)
    state = arm(%{state | entries: entries}, scope, record, now)
    {:reply, {:ok, action, record}, state}
  end

  defp delete_entry(state, id, %Record{} = record) do
    watcher = Map.get(state.watchers, id, %{})
    {nil, state} = drop_grant(state, id)
    {:reply, {:ok, record, watcher[:owner], Map.get(watcher, :closing?, false)}, state}
  end

  defp delete_entry(state, _id, nil), do: {:reply, :not_found, state}

  defp scope(%SubscriptionKey{} = key) do
    %Scope{id: key.id, principal: key.principal, url: key.url, name: key.name}
  end

  # Requests holding this generation can identify retirement after admission
  # reopens. The marker lives as long as the records that reference it.
  defp new_generation(%Record{routed?: true} = record) do
    %{record | lease: make_ref(), retirement: Cancellation.new()}
  end

  defp new_generation(record), do: %{record | lease: make_ref()}

  defp ensure_retirement_marker(%Record{routed?: true} = record) do
    Map.put_new_lazy(record, :retirement, &Cancellation.new/0)
  end

  defp ensure_retirement_marker(record), do: Map.put_new(record, :retirement, nil)

  defp mark_retired(%Record{} = record) do
    case Cancellation.normalize(Map.get(record, :retirement)) do
      {:ok, marker} -> Cancellation.cancel(marker)
      :error -> :ok
    end
  end

  defp mark_retired(nil), do: :ok

  defp retirement_record(%Record{} = record, nil, :current, _now), do: {:ok, record}

  defp retirement_record(%Record{}, %{previous: previous}, :current, now),
    do: {:ok, live_grant(previous, now)}

  defp retirement_record(%Record{lease: lease} = record, nil, lease, _now),
    do: {:ok, record}

  defp retirement_record(%Record{lease: lease}, %{previous: previous}, lease, now),
    do: {:ok, live_grant(previous, now)}

  defp retirement_record(
         %Record{},
         %{previous: %Record{lease: lease, deadline: deadline} = previous},
         lease,
         now
       )
       when deadline > now,
       do: {:ok, drop_previous_secret(previous, now)}

  defp retirement_record(_record, _pending, _lease, _now), do: :not_found

  defp live_grant(%Record{deadline: deadline} = record, now) when deadline > now,
    do: drop_previous_secret(record, now)

  defp live_grant(_missing_or_expired, _now), do: nil

  defp retirement_notice(nil, _message), do: {:ok, :no_notice}

  defp retirement_notice(record, message) do
    with {:ok, signed} <- sign_attempt(record, record.lease, message) do
      {:ok, {record.key, signed}}
    end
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

  defp current(state, id, now) do
    case Map.get(state.entries, id) do
      %Record{deadline: deadline} = record when deadline > now ->
        if activation_owner_alive?(state, id) do
          live = record |> ensure_retirement_marker() |> drop_previous_secret(now)
          {live, %{state | entries: Map.put(state.entries, id, live)}}
        else
          rollback_activation(state, id, now)
        end

      _missing_or_expired ->
        if Map.has_key?(state.pending, id),
          do: rollback_activation(state, id, now),
          else: drop_grant(state, id)
    end
  end

  # A new request may reach the store before the previous owner's DOWN arrives.
  defp activation_owner_alive?(state, id) do
    case Map.get(state.pending, id) do
      %{owner: owner} -> Process.alive?(owner)
      nil -> true
    end
  end

  defp sweep(state, now) do
    Enum.reduce(state.entries, state, fn {id, _record}, current_state ->
      {_record, updated} = current(current_state, id, now)
      updated
    end)
  end

  defp attach_owner(state, scope, lease, owner, remaining) do
    case Map.get(state.watchers, scope) do
      nil ->
        watch(state, scope, lease, owner, remaining)

      %{owner: ^owner} = watcher when not is_map_key(watcher, :closing?) ->
        {:reply, {:ok, self(), activation_committed?(state, scope)}, state}

      %{owner: existing} = watcher ->
        if Process.alive?(existing) do
          {:reply, {:error, :lease_in_use}, state}
        else
          cancel_watch(watcher)
          watch(state, scope, lease, owner, remaining)
        end
    end
  end

  defp watch(state, scope, lease, owner, remaining) do
    watcher = %{
      owner: owner,
      lease: lease,
      monitor: Process.monitor(owner),
      timer: :erlang.start_timer(remaining, self(), {:lease, scope})
    }

    state = %{state | watchers: Map.put(state.watchers, scope, watcher)}
    {:reply, {:ok, self(), activation_committed?(state, scope)}, state}
  end

  defp activation_committed?(state, scope), do: not Map.has_key?(state.pending, scope)

  defp arm(state, _scope, nil, _now), do: state

  defp arm(state, scope, %Record{deadline: deadline}, now) do
    case Map.get(state.watchers, scope) do
      nil ->
        state

      watcher ->
        Process.cancel_timer(watcher.timer)
        timer = :erlang.start_timer(deadline - now, self(), {:lease, scope})
        %{state | watchers: Map.put(state.watchers, scope, %{watcher | timer: timer})}
    end
  end

  defp remove(state, scope) do
    {watcher, watchers} = Map.pop(state.watchers, scope)

    if watcher do
      cancel_watch(watcher)
      notify_close(watcher)
    end

    state = clear_activation(state, scope)
    %{state | entries: Map.delete(state.entries, scope), watchers: watchers}
  end

  defp notify_close(%{closing?: true}), do: :ok

  defp notify_close(watcher),
    do: send(watcher.owner, {:snodo_webhook_lease_closed, self(), watcher.lease})

  defp cancel_watch(watcher) do
    Process.cancel_timer(watcher.timer)
    Process.demonitor(watcher.monitor, [:flush])
  end

  @doc false
  def await_worker(owner), do: await_worker(owner, @worker_shutdown_ms)

  defp await_worker(nil, _timeout), do: :ok

  defp await_worker(owner, timeout) do
    monitor = Process.monitor(owner)

    receive do
      {:DOWN, ^monitor, :process, ^owner, :noconnection} ->
        {:error, :worker_shutdown_unconfirmed}

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        :ok
    after
      timeout ->
        Process.demonitor(monitor, [:flush])
        {:error, :worker_shutdown_timeout}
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
