defmodule Snodo.Session do
  @moduledoc """
  One initialize-era session: the state a 2025-11-25 or 2025-06-18 client
  shares with the server between `initialize` and the end of the session.

  Sessions are opt-in. A transport given the `sessions:` option starts one
  process per session: `Snodo.Transport.StreamableHTTP.Server` and
  `Snodo.Transport.Plug` for each `initialize` (through
  `Snodo.Session.Manager`, which issues the `Mcp-Session-Id`), and
  `Snodo.Transport.Stdio` for its connection, which needs no ID. Without the
  option the dialects run sessionless, as before. 2026-07-28 requests never
  use a session.

  The process holds the negotiated version, the client's capabilities and
  information, the principal that created the session, the log level set with
  `logging/setLevel`, the resources the client subscribed to, the standalone
  stream, the server's requests waiting for the client's answers, and the
  client's requests in flight, so `notifications/cancelled` can reach them.

  A handler written for 2026-07-28 input requests serves these clients
  unchanged: it returns `Snodo.Result.input_required/1` with
  `Snodo.Elicitation`, `Snodo.Sampling`, or `Snodo.Roots` requests, and the
  transport sends each one to the client as its own JSON-RPC request on the
  original request's response stream, waits for the answers, and calls the
  handler again with them in `Snodo.Context.input_responses`. The
  request's deadline covers every round.

  With a `:subscription_source` on the runtime, the session opens it for the
  list changes the server advertises and the resources the client subscribes
  to with `resources/subscribe`, along with configured extension filters.
  It sends each event on the standalone `GET` stream over HTTP or the
  connection over stdio. An event
  that arrives while no standalone stream is open is dropped unless replay
  was enabled and a resumable GET stream has already opened.

  A transport passes this snapshot to the dialect. On a process-backed
  session it becomes `Snodo.Context.session`. The in-process client uses a
  snapshot with a nil `pid` to carry initialize capabilities and client
  identity.
  """

  use GenServer, restart: :temporary

  alias Snodo.Context
  alias Snodo.Extension.Registry, as: ExtensionRegistry
  alias Snodo.Session.Replay
  alias Snodo.Subscription
  alias Snodo.Transport.Context, as: TransportContext

  @enforce_keys [:pid]
  defstruct [
    :id,
    :pid,
    :protocol_version,
    :client_info,
    :log_level,
    :notification_scope,
    client_capabilities: %{},
    ready?: false,
    event_replay?: false
  ]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          pid: pid() | nil,
          protocol_version: String.t() | nil,
          client_info: map() | nil,
          client_capabilities: map(),
          log_level: Snodo.Logging.level() | nil,
          notification_scope: String.t() | nil,
          ready?: boolean(),
          event_replay?: boolean()
        }

  @id_bytes 24
  # The same bound as one subscriptions/listen request; the source and its
  # worker keep a copy of the list.
  @max_resource_subscriptions 1_000
  @subscription_keys [:subscription, :extension_subscription]

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc false
  @spec info(pid()) :: t()
  def info(pid), do: GenServer.call(pid, :info)

  @doc false
  def notification_source(%__MODULE__{pid: pid, notification_scope: scope})
      when is_pid(pid) and is_binary(scope),
      do: call(pid, {:notification_source, scope}, nil)

  def notification_source(_session), do: nil

  @doc false
  # Returns the session's snapshot when `principal` is the one it is bound
  # to, and counts as activity.
  @spec admit(pid(), term()) :: {:ok, t()} | :error
  def admit(pid, principal), do: call(pid, {:admit, principal}, :error)

  @doc false
  # Records the result of a successful `initialize`; `auth` is that request's,
  # which the subscription source sees until a resources/subscribe request
  # brings its own.
  @spec ready(pid(), String.t(), map() | nil, map(), term()) :: :ok
  def ready(pid, version, client_info, client_capabilities, auth),
    do: call(pid, {:ready, version, client_info, client_capabilities, auth}, :ok)

  @doc false
  @spec put_log_level(pid(), Snodo.Logging.level()) :: :ok
  def put_log_level(pid, level), do: call(pid, {:log_level, level}, :ok)

  @doc false
  @spec subscribe(pid(), String.t(), Context.t()) :: :ok | {:error, Snodo.Error.t()}
  def subscribe(pid, uri, context), do: call(pid, {:subscribe, uri, context}, :ok)

  @doc false
  @spec unsubscribe(pid(), String.t()) :: :ok | {:error, Snodo.Error.t()}
  def unsubscribe(pid, uri), do: call(pid, {:unsubscribe, uri}, :ok)

  @doc """
  Makes `stream` the session's standalone stream.

  For an HTTP stack that serves the `{:standalone, session}` result of
  `Snodo.Transport.StreamableHTTP.prepare/3` itself. The session sends
  `stream` `{:mcp_session_message, session_pid, ref, message}` for each
  notification, and sends the next one only after `stream` replies with
  `send(session_pid, {:mcp_session_written, ref, :ok | {:error, reason}})`.
  The session watches `stream` and detaches it when it exits. Returns
  `{:error, :conflict}` when the session already has a standalone stream,
  which HTTP answers with 409, and `{:error, :closed}` when the session has
  ended.
  """
  @spec attach_stream(pid(), pid()) :: :ok | {:error, :conflict | :closed}
  def attach_stream(pid, stream), do: call(pid, {:attach_stream, stream}, {:error, :closed})

  @doc """
  Attaches a resumable HTTP GET stream and returns the initial frames to write.

  Pass `nil` for a new stream or the client's last event ID to resume one.
  Write the returned `{id, json}` frames in order before reading live
  messages. An empty payload carries the starting cursor. Each live
  message arrives as `{:mcp_session_event, session_pid, ref, frame}` and
  needs the same acknowledgement as in `attach_stream/2`.

  Returns `{:error, :cursor_unavailable}` if replay is disabled or the
  cursor is outside the retained stream. Conflict and closure have the
  same meaning as in `attach_stream/2`.
  """
  @spec attach_stream(pid(), pid(), String.t() | nil) ::
          {:ok, [{String.t(), binary()}]} | {:error, :conflict | :closed | :cursor_unavailable}
  def attach_stream(pid, stream, cursor),
    do: call(pid, {:attach_replay_stream, stream, cursor}, {:error, :closed})

  @doc false
  # Allocates the ID of a server-to-client request whose answer goes to the
  # caller as `{:mcp_session_answer, session, id, response}`.
  @spec open_request(pid()) :: {:ok, pos_integer()} | {:error, :closed}
  def open_request(pid), do: call(pid, :open_request, {:error, :closed})

  @doc false
  @spec close_request(pid(), pos_integer()) :: :ok
  def close_request(pid, id), do: call(pid, {:close_request, id}, :ok)

  @doc false
  # Routes a client's JSON-RPC response to the request waiting for it.
  @spec deliver(pid(), map()) :: :ok | {:error, :unknown}
  def deliver(pid, response), do: call(pid, {:deliver, response}, {:error, :unknown})

  @doc false
  # Records a client request in flight; `cancel` is called with the reason
  # when the client cancels it. The entry goes when the caller exits.
  @spec track(pid(), term(), (term() -> term())) :: :ok
  def track(pid, request_id, cancel), do: call(pid, {:track, request_id, cancel}, :ok)

  @doc false
  @spec untrack(pid(), term()) :: :ok
  def untrack(pid, request_id), do: call(pid, {:untrack, request_id}, :ok)

  @doc false
  @spec cancel(pid(), term(), term()) :: :ok
  def cancel(pid, request_id, reason), do: call(pid, {:cancel, request_id, reason}, :ok)

  @doc false
  @spec close(pid()) :: :ok
  def close(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end

  # A session that has ended answers as if it never existed.
  defp call(pid, request, closed) do
    GenServer.call(pid, request)
  catch
    :exit, _reason -> closed
  end

  @impl true
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)

    state = %{
      id: nil,
      registry: Keyword.get(opts, :registry),
      runtime: runtime,
      principal: Keyword.get(opts, :principal),
      idle_timeout: Keyword.get(opts, :idle_timeout, :infinity),
      idle_timer: nil,
      version: nil,
      client_info: nil,
      client_capabilities: %{},
      log_level: nil,
      ready?: false,
      stream: nil,
      writing: nil,
      event_replay: Keyword.get(opts, :event_replay),
      replay: nil,
      replay_timer: nil,
      outgoing: %{},
      next_id: 1,
      tracked: %{},
      uris: %{},
      auth: nil,
      notification_scope: nil,
      subscription: nil,
      extension_subscription: nil,
      pending_events: %{},
      owner: watch_owner(Keyword.get(opts, :owner))
    }

    with {:ok, state} <- register(state) do
      state = attach_initial_stream(state, Keyword.get(opts, :stream))
      {:ok, schedule_idle(state)}
    end
  end

  # The process handling initialize. A session whose initialization never
  # completes, because that request was refused or its client went away,
  # ends with it rather than waiting for the idle timeout.
  defp watch_owner(owner) when is_pid(owner), do: Process.monitor(owner)
  defp watch_owner(nil), do: nil

  defp register(%{registry: nil} = state), do: {:ok, state}

  defp register(%{registry: {module, options}} = state) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(@id_bytes), padding: false)

    case module.register(options, id, self()) do
      :ok -> {:ok, %{state | id: id}}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp attach_initial_stream(state, nil), do: state

  defp attach_initial_stream(state, stream) when is_pid(stream),
    do: %{state | stream: %{pid: stream, monitor: Process.monitor(stream)}}

  @impl true
  def handle_call(:info, _from, state), do: {:reply, snapshot(state), state}

  def handle_call({:notification_source, scope}, _from, %{notification_scope: scope} = state),
    do: {:reply, state.runtime.subscription_source, state}

  def handle_call({:notification_source, _scope}, _from, state), do: {:reply, nil, state}

  def handle_call({:admit, principal}, _from, state) do
    if principal == state.principal,
      do: {:reply, {:ok, snapshot(state)}, schedule_idle(state)},
      else: {:reply, :error, state}
  end

  def handle_call({:ready, version, client_info, capabilities, auth}, _from, state) do
    _demonitored = if state.owner, do: Process.demonitor(state.owner, [:flush])

    state = %{
      state
      | owner: nil,
        version: version,
        client_info: client_info,
        client_capabilities: capabilities,
        auth: auth,
        notification_scope: notification_scope(state),
        ready?: true,
        log_level: nil,
        uris: %{}
    }

    # A source that refuses the list changes leaves the session without them,
    # as one that is not configured does.
    state =
      case reopen_subscription(state, nil) do
        {:ok, state} -> state
        {:error, _error} -> stop_subscription(state, :subscription, :complete)
      end

    state =
      case open_extension_subscription(state) do
        {:ok, subscription} -> replace_subscription(state, :extension_subscription, subscription)
        {:error, _error} -> stop_subscription(state, :extension_subscription, :complete)
      end

    {:reply, :ok, schedule_idle(state)}
  end

  def handle_call({:log_level, level}, _from, state),
    do: {:reply, :ok, %{state | log_level: level}}

  def handle_call({:subscribe, uri, context}, _from, state) do
    cond do
      Map.has_key?(state.uris, uri) ->
        {:reply, :ok, state}

      map_size(state.uris) >= @max_resource_subscriptions ->
        error =
          Snodo.Error.invalid_params(
            "A session subscribes to at most #{@max_resource_subscriptions} resources"
          )

        {:reply, {:error, error}, state}

      true ->
        change_uris(state, Map.put(state.uris, uri, true), context)
    end
  end

  def handle_call({:unsubscribe, uri}, _from, state) do
    if Map.has_key?(state.uris, uri),
      do: change_uris(state, Map.delete(state.uris, uri), nil),
      else: {:reply, :ok, state}
  end

  def handle_call({:attach_stream, _stream}, _from, %{stream: %{}} = state),
    do: {:reply, {:error, :conflict}, state}

  def handle_call({:attach_stream, stream}, _from, state) do
    state = %{state | stream: %{pid: stream, monitor: Process.monitor(stream)}}
    {:reply, :ok, set_replay(state, nil)}
  end

  def handle_call({:attach_replay_stream, _stream, _cursor}, _from, %{stream: %{}} = state),
    do: {:reply, {:error, :conflict}, state}

  def handle_call({:attach_replay_stream, stream, cursor}, _from, state) do
    with true <- replay_enabled?(state),
         {:ok, replay, frames} <- open_replay(state, cursor) do
      state = %{state | stream: %{pid: stream, monitor: Process.monitor(stream)}}
      {:reply, {:ok, frames}, set_replay(state, replay)}
    else
      {:error, replay} -> {:reply, {:error, :cursor_unavailable}, set_replay(state, replay)}
      _unavailable -> {:reply, {:error, :cursor_unavailable}, state}
    end
  end

  def handle_call(:open_request, {caller, _tag}, state) do
    id = state.next_id
    entry = %{pid: caller, monitor: Process.monitor(caller)}

    state = %{state | next_id: id + 1, outgoing: Map.put(state.outgoing, id, entry)}
    {:reply, {:ok, id}, state}
  end

  def handle_call({:close_request, id}, _from, state),
    do: {:reply, :ok, drop_outgoing(state, id)}

  def handle_call({:deliver, %{"id" => id} = response}, _from, state) do
    case Map.fetch(state.outgoing, id) do
      {:ok, %{pid: pid}} ->
        send(pid, {:mcp_session_answer, self(), id, response})
        {:reply, :ok, state |> drop_outgoing(id) |> schedule_idle()}

      :error ->
        {:reply, {:error, :unknown}, state}
    end
  end

  def handle_call({:deliver, _response}, _from, state), do: {:reply, {:error, :unknown}, state}

  def handle_call({:track, request_id, cancel}, {caller, _tag}, state) do
    state = untrack_request(state, request_id)
    entry = %{cancel: cancel, monitor: Process.monitor(caller)}
    {:reply, :ok, %{state | tracked: Map.put(state.tracked, request_id, entry)}}
  end

  def handle_call({:untrack, request_id}, _from, state),
    do: {:reply, :ok, untrack_request(state, request_id)}

  def handle_call({:cancel, request_id, reason}, _from, state) do
    case Map.fetch(state.tracked, request_id) do
      {:ok, %{cancel: cancel}} ->
        _ignored = safe_cancel(cancel, reason)
        {:reply, :ok, untrack_request(state, request_id)}

      :error ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:mcp_session_idle, token}, %{idle_timer: {_timer, token}} = state) do
    if active?(state),
      do: {:noreply, schedule_idle(state)},
      else: {:stop, :normal, state}
  end

  def handle_info({:mcp_session_idle, _stale}, state), do: {:noreply, state}

  def handle_info({:mcp_replay_expiry, token}, %{replay_timer: {_timer, _expiry, token}} = state) do
    replay = Replay.prune(state.replay, System.monotonic_time(:millisecond))
    {:noreply, set_replay(%{state | replay_timer: nil}, replay)}
  end

  def handle_info({:mcp_session_written, ref, result}, %{writing: {ref, worker}} = state) do
    state = if result == :ok, do: state, else: detach_stream(state)
    {:noreply, finish_write(state, worker)}
  end

  def handle_info({:mcp_session_written, _ref, _result}, state), do: {:noreply, state}

  def handle_info({:mcp_subscription, worker, outcome}, state) do
    case subscription_key(state, :worker, worker) do
      nil -> {:noreply, state}
      key -> {:noreply, receive_source_event(state, key, worker, outcome)}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{owner: monitor} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {:noreply, handle_down(state, monitor)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(@subscription_keys, &close_subscription(Map.fetch!(state, &1), :disconnected))

    Enum.each(state.outgoing, fn {id, %{pid: pid}} ->
      send(pid, {:mcp_session_answer, self(), id, :closed})
    end)

    case state do
      %{registry: {module, options}, id: id} when is_binary(id) -> module.unregister(options, id)
      _unregistered -> :ok
    end

    :ok
  end

  defp snapshot(state) do
    %__MODULE__{
      id: state.id,
      pid: self(),
      protocol_version: state.version,
      client_info: state.client_info,
      client_capabilities: state.client_capabilities,
      log_level: state.log_level,
      notification_scope: state.notification_scope,
      ready?: state.ready?,
      event_replay?: replay_enabled?(state)
    }
  end

  defp notification_scope(%{runtime: %{subscription_source: nil}}), do: nil

  defp notification_scope(_state),
    do: Base.url_encode64(:crypto.strong_rand_bytes(@id_bytes), padding: false)

  # Detaching grants demand only for a write that was holding it. Otherwise
  # the worker already has a pending pull.
  defp handle_down(%{stream: %{monitor: monitor}, writing: nil} = state, monitor),
    do: detach_stream(state)

  defp handle_down(%{stream: %{monitor: monitor}, writing: {_ref, worker}} = state, monitor),
    do: state |> detach_stream() |> finish_write(worker)

  defp handle_down(state, monitor) do
    case subscription_key(state, :monitor, monitor) do
      nil -> drop_monitored_request(state, monitor)
      key -> stop_subscription(state, key, {:error, :worker_down})
    end
  end

  defp drop_monitored_request(state, monitor) do
    outgoing =
      Enum.find_value(state.outgoing, fn {id, entry} -> if entry.monitor == monitor, do: id end)

    tracked =
      Enum.find_value(state.tracked, fn {id, entry} -> if entry.monitor == monitor, do: id end)

    cond do
      not is_nil(outgoing) -> %{state | outgoing: Map.delete(state.outgoing, outgoing)}
      not is_nil(tracked) -> %{state | tracked: Map.delete(state.tracked, tracked)}
      true -> state
    end
  end

  defp drop_outgoing(state, id) do
    case Map.pop(state.outgoing, id) do
      {nil, _outgoing} ->
        state

      {%{monitor: monitor}, outgoing} ->
        Process.demonitor(monitor, [:flush])
        %{state | outgoing: outgoing}
    end
  end

  defp untrack_request(state, request_id) do
    case Map.pop(state.tracked, request_id) do
      {nil, _tracked} ->
        state

      {%{monitor: monitor}, tracked} ->
        Process.demonitor(monitor, [:flush])
        %{state | tracked: tracked}
    end
  end

  defp safe_cancel(cancel, reason) do
    cancel.(reason)
  catch
    _kind, _reason -> :ok
  end

  defp detach_stream(%{stream: nil} = state), do: state

  defp detach_stream(%{stream: %{monitor: monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    %{state | stream: nil}
  end

  # A session with work in flight or an open stream is in use, however long
  # since its last request.
  defp active?(state),
    do: state.outgoing != %{} or state.tracked != %{} or not is_nil(state.stream)

  defp schedule_idle(%{idle_timeout: :infinity} = state), do: state

  # Each timer carries its own token, so one that fired before it could be
  # cancelled is recognized as stale.
  defp schedule_idle(state) do
    _cancelled = with {timer, _token} <- state.idle_timer, do: Process.cancel_timer(timer)
    token = make_ref()
    timer = Process.send_after(self(), {:mcp_session_idle, token}, state.idle_timeout)
    %{state | idle_timer: {timer, token}}
  end

  # Subscriptions. The source is opened for the list changes the server
  # advertises and the resources the client subscribed to, and opened again
  # when that set changes. `context` carries the auth of the request that
  # changed it; the first request's auth is kept otherwise.

  # A refused open answers the request with the source's error and leaves the
  # session's resources and subscription as they were.
  defp change_uris(state, uris, context) do
    case reopen_subscription(%{state | uris: uris}, context) do
      {:ok, changed} -> {:reply, :ok, changed}
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  # The new subscription is opened before the old one is closed, so the old
  # one still runs when the source refuses the new filter.
  defp reopen_subscription(%{ready?: false} = state, _context), do: {:ok, state}

  defp reopen_subscription(state, context) do
    state = if context, do: %{state | auth: context.auth}, else: state

    case open_subscription(state, requested_filter(state), subscription_context(state)) do
      {:ok, subscription} ->
        {:ok, replace_subscription(state, :subscription, subscription)}

      {:error, error} ->
        {:error, error}
    end
  end

  defp open_extension_subscription(%{runtime: %{subscription_source: nil}}), do: {:ok, nil}

  defp open_extension_subscription(state) do
    with {:ok, filter, context} <-
           ExtensionRegistry.session_subscription_filters(
             state.runtime.extension_registry,
             subscription_context(state)
           ) do
      open_subscription(state, filter, context)
    end
  end

  defp open_subscription(state, filter, context) do
    with %{subscription_source: source} when not is_nil(source) <- state.runtime,
         true <- state.ready?,
         true <- map_size(filter) > 0,
         {:ok, subscription} <-
           Subscription.open(
             source,
             filter,
             context,
             state.runtime.extension_registry,
             self()
           ) do
      {worker, monitor} = Subscription.start_worker(subscription, self())
      :ok = Subscription.continue(worker)
      {:ok, %{subscription: subscription, worker: worker, monitor: monitor}}
    else
      {:error, %Snodo.Error{} = error} -> {:error, error}
      {:error, _reason} -> {:error, Snodo.Error.internal("Could not open the subscription")}
      _none -> {:ok, nil}
    end
  end

  defp replace_subscription(state, key, subscription) do
    state = stop_subscription(state, key, :complete)
    Map.put(state, key, subscription)
  end

  defp subscription_key(state, field, value) do
    Enum.find(@subscription_keys, fn key -> match?(%{^field => ^value}, Map.get(state, key)) end)
  end

  defp requested_filter(state) do
    capabilities = state.runtime.capabilities

    %{}
    |> put_flag("toolsListChanged", get_in(capabilities, ["tools", "listChanged"]))
    |> put_flag("promptsListChanged", get_in(capabilities, ["prompts", "listChanged"]))
    |> put_flag("resourcesListChanged", get_in(capabilities, ["resources", "listChanged"]))
    |> put_uris(state.uris, get_in(capabilities, ["resources", "subscribe"]))
  end

  defp put_flag(filter, key, true), do: Map.put(filter, key, true)
  defp put_flag(filter, _key, _setting), do: filter

  defp put_uris(filter, uris, true) do
    if map_size(uris) > 0,
      do: Map.put(filter, "resourceSubscriptions", uris |> Map.keys() |> Enum.sort()),
      else: filter
  end

  defp put_uris(filter, _uris, _setting), do: filter

  defp subscription_context(state) do
    {:ok, protocol} =
      Snodo.Protocol.Registry.fetch(state.runtime.protocol_registry, state.version)

    %Context{
      protocol_version: state.version,
      protocol: protocol,
      transport: %TransportContext{transport: :session, metadata: %{session: snapshot(state)}},
      session: snapshot(state),
      auth: state.auth,
      server_info: state.runtime.server_info,
      server_capabilities: state.runtime.capabilities,
      client_info: state.client_info,
      client_capabilities: state.client_capabilities
    }
  end

  defp receive_source_event(%{writing: nil} = state, key, worker, outcome),
    do: handle_event(state, key, worker, outcome)

  # Each worker has at most one outstanding pull. Hold its result until the
  # shared stream acknowledges the current write.
  defp receive_source_event(state, _key, worker, outcome),
    do: %{state | pending_events: Map.put(state.pending_events, worker, outcome)}

  defp handle_event(state, key, worker, {:ok, event}) do
    %{subscription: subscription} = Map.fetch!(state, key)

    case Subscription.notification(subscription, event) do
      {:ok, notification} -> write_standalone(state, key, worker, notification)
      :drop -> continue_worker(state, worker)
      {:error, _error} -> stop_subscription(state, key, {:error, :invalid_event})
    end
  end

  defp handle_event(state, key, _worker, :closed), do: stop_subscription(state, key, :complete)

  defp handle_event(state, key, _worker, {:error, reason}),
    do: stop_subscription(state, key, {:error, reason})

  defp replay_enabled?(state),
    do: state.version == "2025-11-25" and not is_nil(state.event_replay)

  defp open_replay(state, nil) do
    {replay, frame} = Replay.start(state.event_replay, System.monotonic_time(:millisecond))
    {:ok, replay, [frame]}
  end

  defp open_replay(%{replay: nil}, _cursor), do: :error

  defp open_replay(state, cursor),
    do: Replay.after_cursor(state.replay, cursor, System.monotonic_time(:millisecond))

  defp set_replay(state, replay) do
    state = %{state | replay: replay}
    expiry = Replay.next_expiry(replay)

    case state.replay_timer do
      {_timer, ^expiry, _token} ->
        state

      nil ->
        %{state | replay_timer: schedule_replay_expiry(expiry)}

      {timer, _old_expiry, _token} ->
        _remaining = Process.cancel_timer(timer)
        %{state | replay_timer: schedule_replay_expiry(expiry)}
    end
  end

  defp schedule_replay_expiry(nil), do: nil

  defp schedule_replay_expiry(expiry) do
    token = make_ref()
    delay = max(expiry - System.monotonic_time(:millisecond), 0)
    timer = Process.send_after(self(), {:mcp_replay_expiry, token}, min(delay, 4_294_967_295))
    {timer, expiry, token}
  end

  defp write_standalone(%{replay: %Replay{} = replay} = state, key, worker, notification) do
    case encode_replay_notification(notification) do
      {:ok, json} ->
        {replay, frame} = Replay.append(replay, json, System.monotonic_time(:millisecond))
        state |> set_replay(replay) |> deliver_replay_frame(worker, frame)

      :error ->
        stop_subscription(state, key, {:error, :invalid_event})
    end
  end

  defp write_standalone(%{stream: nil} = state, _key, worker, _notification),
    do: continue_worker(state, worker)

  defp write_standalone(%{stream: %{pid: pid}} = state, _key, worker, notification) do
    ref = make_ref()
    send(pid, {:mcp_session_message, self(), ref, notification})
    %{state | writing: {ref, worker}}
  end

  defp encode_replay_notification(notification) do
    {:ok, JSON.encode!(notification)}
  rescue
    _error in [ArgumentError, ErlangError, Protocol.UndefinedError] -> :error
  end

  defp deliver_replay_frame(%{stream: nil} = state, worker, _frame),
    do: continue_worker(state, worker)

  defp deliver_replay_frame(%{stream: %{pid: pid}} = state, worker, frame) do
    ref = make_ref()
    send(pid, {:mcp_session_event, self(), ref, frame})
    %{state | writing: {ref, worker}}
  end

  defp continue_worker(state, worker) do
    :ok = Subscription.continue(worker)
    state
  end

  defp finish_write(state, worker) do
    state = %{state | writing: nil}

    state =
      if subscription_key(state, :worker, worker), do: continue_worker(state, worker), else: state

    drain_pending(state)
  end

  defp drain_pending(%{writing: nil, pending_events: pending} = state)
       when map_size(pending) > 0 do
    [{worker, outcome} | _rest] = Map.to_list(pending)
    key = subscription_key(state, :worker, worker)
    state = %{state | pending_events: Map.delete(pending, worker)}
    state |> handle_event(key, worker, outcome) |> drain_pending()
  end

  defp drain_pending(state), do: state

  defp stop_subscription(state, key, reason) do
    case Map.get(state, key) do
      %{worker: worker} = subscription ->
        close_subscription(subscription, reason)

        state
        |> Map.put(key, nil)
        |> Map.update!(:pending_events, &Map.delete(&1, worker))

      nil ->
        state
    end
  end

  defp close_subscription(nil, _reason), do: :ok

  defp close_subscription(%{subscription: subscription, worker: worker, monitor: monitor}, reason) do
    :ok = Subscription.close(subscription, reason)
    if worker, do: Subscription.stop_worker(worker, monitor)
    :ok
  end
end
