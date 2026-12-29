defmodule Snodo.Transport.StreamableHTTP.Server do
  @moduledoc """
  Small dependency-free HTTP/1.1 listener for `Snodo.Transport.StreamableHTTP`.

  It is intentionally a binding, not a web framework. An accepted connection
  serves further requests after a complete response (HTTP/1.1 keep-alive),
  bounded by `:keepalive_timeout` and `:max_keepalive_requests`. It closes after
  an error response, a stream, `Connection: close`, or an HTTP/1.0 request.
  Header admission happens in
  the connection process; admitted MCP work runs through the reusable bounded
  `Snodo.Server.Executor`. A peer disconnect while work is pending cancels that
  execution and tears down its reply owner.

  `:request_timeout` bounds queue wait plus execution and defaults to
  30,000 ms, including with an injected executor. Progress does not extend
  the deadline. `:max_queue_wait` sets an optional shorter queue cap for an
  owned executor, defaulting to `:infinity`. Configure an injected executor
  directly. Body reads and socket writes have their own transport bounds.

  Connection and stream bounds, each a positive integer:

    * `:max_connections` - the most connections open at once, default 1,024. A
      connection accepted at the limit is closed without being read. Keep it
      below the process's open file limit (`ulimit -n`), which also covers
      files, ports, and outbound sockets. If accepting fails because
      descriptors or buffers run out, the listener logs a warning and retries
      every 100 ms instead of stopping.
    * `:backlog` - the listen socket's queue of connections not yet accepted,
      default 1,024, matching `:max_connections`. The kernel caps it, on Linux
      at `net.core.somaxconn`, and decides what happens to connection attempts
      that overflow it. On one Linux machine, a burst of 1,000 connections
      against a backlog of 128 had clients retrying after about a second,
      before any other limit applied.
    * `:head_timeout` - milliseconds from accept until the request head must be
      complete, default 10,000. `:read_timeout` (default 5,000) still bounds
      each read; this deadline bounds the whole head, so a client that sends it
      a byte at a time is closed when the deadline passes.
    * `:keepalive_timeout` - milliseconds an idle connection waits for the next
      request after a response, default 5,000. The `:head_timeout` for that
      request starts when its first bytes arrive.
    * `:max_keepalive_requests` - the most requests one connection serves,
      default 100. The response to the last one carries `Connection: close`.
    * `:request_gate_timeout` - milliseconds allowed for a request gate to
      check the head, default 10,000. A timed-out gate gets a 504 response.
    * `:body_timeout` - milliseconds from the end of the head, or from gate
      admission when a gate is configured, until the request body must be
      read, default 10,000. Each body read returns what has arrived and waits
      at most `:read_timeout`; this deadline bounds the whole body.
    * `:max_subscriptions` - the most `subscriptions/listen` streams open at
      once, default 256. The executor holds one count per listener and returns
      a slot when the connection serving that stream exits. A stream over the
      limit is closed at its source and the request gets 503.
    * `:drain_timeout` - milliseconds the listener waits on shutdown for open
      connections to finish, default 5,000.

  ## Server Cards

  Set `:server_card` to `%{endpoint_url: "https://example.com/mcp"}` to serve
  public discovery metadata under the MCP path at `/server-card`. The default
  is `false`. The card route uses wildcard CORS, applies `:allowed_hosts`,
  and runs before the request gate.

  ## Initialize-era sessions

  `sessions: true`, or a keyword list of `Snodo.Session.Manager` options
  (`:max_sessions`, `:idle_timeout`, `:registry`, `:principal`), gives clients
  of the enabled initialize-era dialects a `Snodo.Session`, as described in
  `Snodo.Transport.StreamableHTTP`. The listener starts its own manager and
  stops it on shutdown. Sessions are off by default: the dialects then run
  sessionless and `GET` and `DELETE` get 405. With a `:request_gate`, the
  identity it returns is the auth value a session is bound to.

  With sessions on, a handler's input requests are written as SSE events on
  the request's response stream, and `GET` opens the session's standalone
  stream, which sends a keepalive comment every `:subscription_keepalive_ms`.
  A `notifications/cancelled` for a request in flight on the session cancels
  it. Sessions live on this node, so several listeners behind a load balancer
  need sticky routing by `Mcp-Session-Id`.

  ## Shutdown

  The listener drains when it terminates, including when its supervisor stops
  it:

    1. The listening socket closes, so new connections are refused.
    2. A connection whose request head or body is still arriving gets 503 and
       closes. A request read in full before the drain began is admitted and
       runs to its response.
    3. Each open `subscriptions/listen` stream gets its successful completion
       response, its source is closed with reason `:shutdown`, and the
       connection closes.
    4. Connections still open when `:drain_timeout` passes are killed, which
       cancels their executor work and closes their subscription sources.
    5. An executor the listener started is stopped. An application-owned
       executor keeps running.

  `child_spec/1` sets the child's `:shutdown` to `:drain_timeout` plus 5,000
  ms, the default worker shutdown, so the supervisor does not kill the
  listener during the drain. A child spec that overrides `:shutdown` must keep
  it above `:drain_timeout`. A listener that is killed does not drain.

  Applications that already run Plug, Bandit, or Cowboy can translate their
  request into `Snodo.Transport.StreamableHTTP.Request` and use the pure adapter
  directly instead of starting this listener.

  The listener has no built-in authentication. Set `:request_gate` to a
  `{module, options}` implementing `Snodo.Transport.StreamableHTTP.RequestGate`
  to serve discovery routes and authenticate requests before reading their
  bodies. A verified identity returned by the gate is available to
  `Snodo.Authorization`. `snodo_oauth` provides an OAuth resource-server gate.

  The listener serves plaintext HTTP. It warns when bound outside loopback,
  including when a request gate is configured. Bind it privately behind a TLS
  reverse proxy, or run `Snodo.Transport.Plug` in an HTTP server with TLS.
  """

  @behaviour Snodo.Transport
  use GenServer
  require Logger

  alias Snodo.Error
  alias Snodo.Progress
  alias Snodo.Server.Executor
  alias Snodo.Session
  alias Snodo.Session.Manager, as: SessionManager
  alias Snodo.Subscription
  alias Snodo.Subscription.RequestOwner
  alias Snodo.Transport.StreamableHTTP
  alias Snodo.Transport.StreamableHTTP.Card
  alias Snodo.Transport.StreamableHTTP.Request
  alias Snodo.Transport.StreamableHTTP.Response
  alias Snodo.Transport.StreamableHTTP.StreamResponse

  @default_ip {127, 0, 0, 1}
  @default_path "/mcp"
  @default_request_timeout 30_000
  @default_read_timeout 5_000
  @default_max_header_bytes 32_768
  @default_max_body_bytes 2_000_000
  @default_subscription_keepalive_ms 15_000
  @default_max_connections 1_024
  @default_backlog 1_024
  @default_head_timeout 10_000
  @default_keepalive_timeout 5_000
  @default_max_keepalive_requests 100
  @default_body_timeout 10_000
  @default_request_gate_timeout 10_000
  @header_name_pattern ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
  @default_max_subscriptions 256
  @default_drain_timeout 5_000
  # Accept errors that clear once descriptors or buffers are freed. The
  # acceptor waits and retries instead of stopping the listener.
  @temporary_accept_errors [:emfile, :enfile, :enobufs, :econnaborted]
  @accept_backoff_ms 100
  # The supervisor's default worker shutdown, kept for the work after a drain.
  @shutdown_margin 5_000

  @impl true
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc """
  Returns a worker child spec whose `:shutdown` exceeds `:drain_timeout` by
  5,000 ms. An invalid `:drain_timeout` is rejected when the listener starts.
  """
  def child_spec(opts) do
    drain_timeout =
      case Keyword.get(opts, :drain_timeout, @default_drain_timeout) do
        timeout when is_integer(timeout) and timeout > 0 -> timeout
        _invalid -> 0
      end

    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      shutdown: drain_timeout + @shutdown_margin
    }
  end

  @doc "Returns the bound IP, actual port, and configured MCP endpoint path."
  @spec address(GenServer.server()) :: {:inet.ip_address(), :inet.port_number(), String.t()}
  def address(server), do: GenServer.call(server, :address)

  @doc "Returns a URL for a listener bound to a local IPv4 or IPv6 address."
  @spec url(GenServer.server()) :: String.t()
  def url(server) do
    {ip, port, path} = address(server)
    host = ip |> :inet.ntoa() |> to_string() |> bracket_ipv6()
    "http://#{host}:#{port}#{path}"
  end

  @impl true
  def init(opts) do
    _previous_trap_exit = Process.flag(:trap_exit, true)
    runtime = Keyword.fetch!(opts, :runtime)
    ip = normalize_ip(Keyword.get(opts, :ip, @default_ip))
    port = Keyword.get(opts, :port, 0)
    path = validate_path!(Keyword.get(opts, :path, @default_path))
    server_card = Card.configure(Keyword.get(opts, :server_card, false), runtime, path)
    request_gate = request_gate!(Keyword.get(opts, :request_gate), path)
    validate_port!(port)

    max_connections = positive_option!(opts, :max_connections, @default_max_connections)
    head_timeout = positive_option!(opts, :head_timeout, @default_head_timeout)
    body_timeout = positive_option!(opts, :body_timeout, @default_body_timeout)

    request_gate_timeout =
      positive_option!(opts, :request_gate_timeout, @default_request_gate_timeout)

    max_subscriptions = positive_option!(opts, :max_subscriptions, @default_max_subscriptions)
    drain_timeout = positive_option!(opts, :drain_timeout, @default_drain_timeout)

    listen_opts = [
      :binary,
      packet: :raw,
      active: false,
      send_timeout: 5_000,
      send_timeout_close: true,
      reuseaddr: true,
      ip: ip,
      backlog: Keyword.get(opts, :backlog, @default_backlog)
    ]

    with {:ok, listen_socket} <- :gen_tcp.listen(port, listen_opts),
         {:ok, {bound_ip, bound_port}} <- :inet.sockname(listen_socket),
         {:ok, connection_supervisor} <- Task.Supervisor.start_link(),
         {:ok, executor, owns_executor?} <- start_executor(opts),
         {:ok, session_manager} <- start_sessions(Keyword.get(opts, :sessions, false)) do
      executor_monitor = Process.monitor(executor)
      server_ref = make_ref()

      connection_opts = %{
        runtime: runtime,
        executor: executor,
        path: path,
        server_card: server_card,
        request_gate: request_gate,
        request_gate_timeout: request_gate_timeout,
        server_ref: server_ref,
        request_timeout: request_timeout!(Keyword.get(opts, :request_timeout, :default)),
        read_timeout: Keyword.get(opts, :read_timeout, @default_read_timeout),
        keepalive_timeout: positive_option!(opts, :keepalive_timeout, @default_keepalive_timeout),
        max_keepalive_requests:
          positive_option!(opts, :max_keepalive_requests, @default_max_keepalive_requests),
        head_timeout: head_timeout,
        body_timeout: body_timeout,
        max_subscriptions: max_subscriptions,
        max_header_bytes: Keyword.get(opts, :max_header_bytes, @default_max_header_bytes),
        max_body_bytes: Keyword.get(opts, :max_body_bytes, @default_max_body_bytes),
        subscription_keepalive_ms:
          validate_keepalive!(
            Keyword.get(opts, :subscription_keepalive_ms, @default_subscription_keepalive_ms)
          ),
        adapter_opts:
          Keyword.take(opts, [
            :allowed_origin_hosts,
            :allowed_hosts
          ]),
        sessions: session_manager && SessionManager.config(session_manager)
      }

      acceptor_state = %{
        listen_socket: listen_socket,
        supervisor: connection_supervisor,
        max_connections: max_connections,
        connections: 0,
        accept_error: nil,
        opts: connection_opts
      }

      acceptor = spawn_link(fn -> accept_loop(acceptor_state) end)
      warn_on_public_bind(bound_ip, bound_port)

      {:ok,
       %{
         address: {bound_ip, bound_port, path},
         acceptor: acceptor,
         connection_supervisor: connection_supervisor,
         drain_timeout: drain_timeout,
         executor: executor,
         executor_monitor: executor_monitor,
         listen_socket: listen_socket,
         owns_executor?: owns_executor?,
         server_ref: server_ref,
         session_manager: session_manager
       }}
    end
  end

  @impl true
  def handle_call(:address, _from, state), do: {:reply, state.address, state}

  @impl true
  def handle_info(
        {:DOWN, monitor, :process, executor, reason},
        %{executor: executor, executor_monitor: monitor} = state
      ) do
    {:stop, {:executor_down, reason}, state}
  end

  def handle_info({:EXIT, acceptor, reason}, %{acceptor: acceptor} = state) do
    {:stop, {:acceptor_down, reason}, state}
  end

  def handle_info({:EXIT, executor, _reason}, %{executor: executor} = state),
    do: {:noreply, state}

  def handle_info({:EXIT, supervisor, _reason}, %{connection_supervisor: supervisor} = state),
    do: {:noreply, state}

  def handle_info({:EXIT, manager, reason}, %{session_manager: manager} = state)
      when not is_nil(manager),
      do: {:stop, {:session_manager_down, reason}, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _closed = :gen_tcp.close(state.listen_socket)
    deadline = System.monotonic_time(:millisecond) + state.drain_timeout
    :ok = drain_connections(state, deadline)
    Process.demonitor(state.executor_monitor, [:flush])

    if state.owns_executor?, do: stop_executor(state.executor)
    if state.session_manager, do: stop_executor(state.session_manager)
    :ok
  end

  # Closing the listening socket ends the acceptor. Once it has exited no
  # connection can start, so the supervisor's children are every connection
  # left to drain. Connections still open at the deadline are killed; the
  # executor cancels work whose submitter died, and a subscription worker
  # closes its source when its owner dies.
  defp drain_connections(state, deadline) do
    :ok = await_acceptor(state.acceptor, deadline)
    connections = connection_pids(state.connection_supervisor)
    monitors = Map.new(connections, fn pid -> {Process.monitor(pid), pid} end)
    Enum.each(connections, &send(&1, {:mcp_http_drain, state.server_ref}))
    await_connections(monitors, deadline)
  end

  defp await_acceptor(acceptor, deadline) do
    monitor = Process.monitor(acceptor)

    receive do
      {:DOWN, ^monitor, :process, ^acceptor, _reason} -> :ok
    after
      remaining(deadline) ->
        Process.exit(acceptor, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^acceptor, _reason} -> :ok
        end
    end
  end

  defp connection_pids(supervisor) do
    Task.Supervisor.children(supervisor)
  catch
    :exit, _reason -> []
  end

  defp await_connections(monitors, _deadline) when map_size(monitors) == 0, do: :ok

  defp await_connections(monitors, deadline) do
    receive do
      {:DOWN, monitor, :process, _pid, _reason} when is_map_key(monitors, monitor) ->
        await_connections(Map.delete(monitors, monitor), deadline)
    after
      remaining(deadline) -> kill_connections(monitors)
    end
  end

  defp kill_connections(monitors) do
    Enum.each(monitors, fn {monitor, pid} ->
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      end
    end)
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp accept_loop(state) do
    case :gen_tcp.accept(state.listen_socket) do
      {:ok, socket} ->
        accepted_at = System.monotonic_time(:millisecond)
        state = state |> recovered() |> reap_connections()
        accept_loop(admit_connection(state, socket, accepted_at))

      {:error, :closed} ->
        :ok

      {:error, reason} when reason in @temporary_accept_errors ->
        accept_loop(back_off(state, reason))

      {:error, reason} ->
        exit({:accept_failed, reason})
    end
  end

  # Waits before retrying a temporary accept error, counting connections that
  # end meanwhile. One warning marks the start of each episode.
  defp back_off(%{accept_error: nil} = state, reason) do
    Logger.warning(
      "Native HTTP listener cannot accept connections (#{inspect(reason)}); " <>
        "retrying every #{@accept_backoff_ms} ms. Check :max_connections " <>
        "against the open file limit."
    )

    back_off(%{state | accept_error: reason}, reason)
  end

  defp back_off(state, _reason) do
    Process.sleep(@accept_backoff_ms)
    reap_connections(state)
  end

  defp recovered(%{accept_error: nil} = state), do: state

  defp recovered(state) do
    Logger.info("Native HTTP listener is accepting connections again.")
    %{state | accept_error: nil}
  end

  # The acceptor monitors every connection process it starts, so the DOWN
  # messages waiting in its mailbox are exactly the connections that ended.
  defp reap_connections(state) do
    receive do
      {:DOWN, _monitor, :process, _pid, _reason} ->
        reap_connections(%{state | connections: state.connections - 1})
    after
      0 -> state
    end
  end

  defp admit_connection(%{connections: count, max_connections: max} = state, socket, _at)
       when count >= max do
    _closed = :gen_tcp.close(socket)
    state
  end

  defp admit_connection(state, socket, accepted_at) do
    case start_connection(state.supervisor, socket, accepted_at, state.opts) do
      {:ok, worker} ->
        _monitor = Process.monitor(worker)
        %{state | connections: state.connections + 1}

      :error ->
        state
    end
  end

  defp start_connection(supervisor, socket, accepted_at, opts) do
    opts = Map.put(opts, :head_deadline, accepted_at + opts.head_timeout)

    result =
      Task.Supervisor.start_child(supervisor, fn ->
        receive do
          {:serve_socket, accepted_socket} -> serve_socket(accepted_socket, opts)
        end
      end)

    case result do
      {:ok, worker} ->
        case :gen_tcp.controlling_process(socket, worker) do
          :ok ->
            send(worker, {:serve_socket, socket})
            {:ok, worker}

          {:error, _reason} ->
            _closed = :gen_tcp.close(socket)
            Process.exit(worker, :kill)
            :error
        end

      {:error, _reason} ->
        _closed = :gen_tcp.close(socket)
        :error
    end
  end

  defp serve_socket(socket, opts) do
    peer = peer_name(socket)
    serve_requests(socket, peer, opts, 1, "")
    _closed = :gen_tcp.close(socket)
    :ok
  catch
    _kind, _reason ->
      _closed = :gen_tcp.close(socket)
      :ok
  end

  # One iteration per request. Only a complete, plain response to a request
  # that allows it keeps the connection open; errors, streams and cancelled
  # requests close it, so the framing is never in doubt.
  defp serve_requests(socket, peer, opts, count, buffer) do
    connection_ref = make_ref()

    {response, next} =
      with {:ok, request, auth, leftover, persistent?} <-
             read_request(socket, peer, connection_ref, buffer, opts),
           :ok <- validate_endpoint(request, opts.path) do
        {execute_request(socket, request, auth, opts), if(persistent?, do: {:keep, leftover})}
      else
        {:response, response} -> {response, nil}
      end

    case response do
      {:subscription_stream, stream_response, worker, response_started?} ->
        # A stream ends the connection. Drop any pipelined bytes that might
        # still reference the request body before serving it.
        serve_subscription(socket, stream_response, worker, opts.server_ref, response_started?)

      response ->
        continue_requests(socket, peer, opts, count, response, next)
    end
  end

  defp continue_requests(socket, peer, opts, count, response, next) do
    keep? =
      match?({:keep, _leftover}, next) and
        match?(%Response{status: status} when status in [200, 202], response) and
        count < opts.max_keepalive_requests

    result = maybe_send_response(socket, response, opts, keep?)

    with true <- keep?,
         :ok <- result,
         {:ok, buffer} <- await_next_request(socket, elem(next, 1), opts) do
      opts =
        Map.put(opts, :head_deadline, System.monotonic_time(:millisecond) + opts.head_timeout)

      serve_requests(socket, peer, opts, count + 1, buffer)
    else
      _close -> :ok
    end
  end

  # Waits for the first bytes of the next request on an idle connection. A
  # drain or an expired idle timeout ends the connection.
  defp await_next_request(_socket, leftover, _opts) when leftover != "", do: {:ok, leftover}

  defp await_next_request(socket, "", opts) do
    case recv_chunk(socket, opts.keepalive_timeout, opts.server_ref) do
      {:ok, data} -> {:ok, data}
      {:error, _reason} -> :close
    end
  end

  defp execute_request(socket, request, auth, opts) do
    adapter_opts = opts.adapter_opts ++ [sessions: opts.sessions, auth: auth]

    case StreamableHTTP.prepare(opts.runtime, request, adapter_opts) do
      {:response, response} ->
        response

      {:standalone, _session} = stream ->
        stream

      {:standalone, _session, _cursor} = stream ->
        stream

      {:ok, prepared} ->
        execute_prepared(socket, request, prepared, auth, opts)
    end
  end

  # An admitted session cancellation can release a request occupying the
  # executor, so it must stay outside that request's execution queue.
  defp execute_prepared(
         _socket,
         _request,
         %{
           kind: :notification,
           session: %Session{},
           raw: %{"method" => "notifications/cancelled"}
         } =
           prepared,
         auth,
         opts
       ) do
    StreamableHTTP.execute(opts.runtime, with_auth(prepared, auth, opts.request_gate))
  end

  defp execute_prepared(socket, request, prepared, auth, opts) do
    prepared = with_auth(prepared, auth, opts.request_gate)
    sink = Progress.sink(self())
    prepared = install_progress(prepared, sink)
    subscription_owner = if prepared.policy.stream_mode == :sse, do: RequestOwner.start(self())

    prepared =
      update_in(prepared.transport.metadata, fn metadata ->
        Map.merge(metadata, %{
          subscription_owner: subscription_owner,
          subscription_slot: subscription_slot(opts)
        })
      end)

    opts = Map.merge(opts, %{progress: Progress.state(sink), progress_started?: false})

    work = fn cancellation ->
      try do
        StreamableHTTP.execute(opts.runtime, prepared, cancellation)
      after
        Progress.close(sink)
      end
    end

    key = {:streamable_http, opts.server_ref, request.connection_ref}
    tracked = tracked_request(prepared)
    opts = Map.put(opts, :cancel_ref, make_ref())

    try do
      # Tracked before submission: the worker can start, and the client can
      # see its effects and cancel it, before submit_execution returns.
      track_request(tracked, opts.executor, key, opts.cancel_ref)

      case submit_execution(opts.executor, key, work, opts.request_timeout) do
        {:ok, execution_ref} ->
          await_execution(socket, opts.executor, execution_ref, key, prepared, opts)

        {:error, :overloaded} ->
          StreamableHTTP.reject(
            opts.runtime,
            prepared,
            Error.internal("Server execution capacity exhausted"),
            503
          )

        {:error, :duplicate_key} ->
          StreamableHTTP.reject(
            opts.runtime,
            prepared,
            Error.invalid_request("Duplicate in-flight HTTP request"),
            400
          )

        {:error, {:executor_unavailable, reason}} ->
          StreamableHTTP.reject(
            opts.runtime,
            prepared,
            Error.internal("Request executor unavailable", reason),
            500
          )
      end
    after
      RequestOwner.stop(subscription_owner)
      Progress.close(sink)
      untrack_request(tracked, opts.cancel_ref)
    end
  end

  # A request on a session can be cancelled with notifications/cancelled,
  # which arrives on another connection and reaches it through the session.
  defp tracked_request(%{session: %Session{pid: pid}, kind: :request, raw: %{"id" => id}}),
    do: {pid, id}

  defp tracked_request(_prepared), do: nil

  # The session runs the callback in its own process. A cancel that reaches
  # the executor before the submission does finds no work; it is handed to
  # this process, which applies it once the work is submitted.
  defp track_request({pid, id}, executor, key, cancel_ref) do
    connection = self()

    Session.track(pid, id, fn reason ->
      case Executor.cancel(executor, key, reason) do
        :ok -> :ok
        {:error, :not_found} -> send(connection, {:mcp_request_cancelled, cancel_ref, reason})
      end
    end)
  end

  defp track_request(nil, _executor, _key, _cancel_ref), do: :ok

  # Untracking is a call to the session, so a cancel it handed over has
  # already arrived and can be discarded.
  defp untrack_request({pid, id}, cancel_ref) do
    Session.untrack(pid, id)

    receive do
      {:mcp_request_cancelled, ^cancel_ref, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp untrack_request(nil, _cancel_ref), do: :ok

  defp with_auth(prepared, _auth, nil), do: prepared
  defp with_auth(prepared, auth, _gate), do: put_in(prepared.transport.metadata[:auth], auth)

  defp install_progress(%{policy: %{stream_mode: :json}} = prepared, _sink), do: prepared

  defp install_progress(
         %{policy: %{stream_mode: :sse, stream_keepalive?: false}} = prepared,
         _sink
       ),
       do: prepared

  defp install_progress(prepared, sink),
    do: put_in(prepared.transport.metadata[:progress_sink], sink)

  defp await_execution(socket, executor, execution_ref, key, prepared, opts) do
    case :inet.setopts(socket, active: :once) do
      :ok ->
        await_execution_message(socket, executor, execution_ref, key, prepared, opts)

      {:error, reason} ->
        cancel_execution(executor, key, {:peer_unavailable, reason}, opts.progress.sink)
    end
  end

  defp await_execution_message(socket, executor, execution_ref, key, prepared, opts) do
    cancel_ref = opts.cancel_ref

    receive do
      {:mcp_execution, ^executor, ^execution_ref, ^key, outcome} ->
        :ok = Progress.close(opts.progress.sink)
        finish_execution(socket, execution_response(outcome, prepared, opts), opts)

      {:mcp_request_cancelled, ^cancel_ref, reason} ->
        _cancelled = cancel_execution(executor, key, reason, opts.progress.sink)
        await_execution_message(socket, executor, execution_ref, key, prepared, opts)

      {:"$gen_call", from, {:mcp_progress, reference, report}} ->
        case receive_progress(socket, opts, reference, from, report) do
          {:ok, opts} ->
            await_execution_message(socket, executor, execution_ref, key, prepared, opts)

          {:error, reason} ->
            cancel_execution(executor, key, {:progress_write_failed, reason}, opts.progress.sink)
        end

      {:"$gen_call", from, {:mcp_stream_message, reference, message}} ->
        case receive_stream_message(socket, opts, reference, from, message) do
          {:ok, opts} ->
            await_execution_message(socket, executor, execution_ref, key, prepared, opts)

          {:error, reason} ->
            cancel_execution(executor, key, {:stream_write_failed, reason}, opts.progress.sink)
        end

      {:tcp_closed, ^socket} ->
        cancel_execution(executor, key, :peer_closed, opts.progress.sink)

      {:tcp_error, ^socket, reason} ->
        cancel_execution(executor, key, {:peer_error, reason}, opts.progress.sink)

      {:tcp, ^socket, _unexpected_data} ->
        await_execution(socket, executor, execution_ref, key, prepared, opts)
    end
  end

  defp receive_progress(socket, opts, reference, from, report) do
    result =
      if opts.progress.sink.reference == reference,
        do: Progress.accept(opts.progress, from, report),
        else: {:error, :wrong_sink}

    case result do
      {:ok, notification, progress} ->
        with :ok <- maybe_start_progress(socket, opts.progress_started?),
             :ok <- send_sse_message(socket, notification) do
          :ok = Progress.reply(from, report, :ok)
          {:ok, %{opts | progress: progress, progress_started?: true}}
        else
          {:error, reason} ->
            :ok = Progress.close(opts.progress.sink)
            :ok = Progress.reply(from, report, {:error, :closed})
            {:error, reason}
        end

      {:error, reason} ->
        :ok = Progress.reply(from, report, {:error, reason})
        {:ok, opts}
    end
  end

  # A server-to-client request made on behalf of this request, on its own
  # response stream.
  defp receive_stream_message(socket, opts, reference, from, message) do
    if opts.progress.sink.reference == reference do
      with :ok <- maybe_start_progress(socket, opts.progress_started?),
           :ok <- send_sse_message(socket, message) do
        GenServer.reply(from, :ok)
        {:ok, %{opts | progress_started?: true}}
      else
        {:error, reason} ->
          GenServer.reply(from, {:error, :closed})
          {:error, reason}
      end
    else
      GenServer.reply(from, {:error, :wrong_sink})
      {:ok, opts}
    end
  end

  defp maybe_start_progress(_socket, true), do: :ok

  defp maybe_start_progress(socket, false) do
    send_stream_headers(socket, 200, [
      {"content-type", "text/event-stream"},
      {"cache-control", "no-cache"},
      {"x-accel-buffering", "no"}
    ])
  end

  # A cancelled request has no response to write on its stream.
  defp finish_execution(_socket, %Response{body: ""}, %{progress_started?: true}), do: nil

  defp finish_execution(socket, %Response{body: body}, %{progress_started?: true}) do
    _send_result = :gen_tcp.send(socket, ["data: ", body, "\r\n\r\n"])
    nil
  end

  defp finish_execution(_socket, %StreamResponse{} = response, opts) do
    # The worker takes ownership before the pending request ends. The socket
    # will serve it after the execution stack releases the request body.
    worker = Subscription.start_notification_worker(response.subscription, self())
    {:subscription_stream, response, worker, opts.progress_started?}
  end

  defp finish_execution(_socket, response, _opts), do: response

  defp execution_response({:completed, %Response{} = response}, _prepared, _opts), do: response

  defp execution_response({:completed, %StreamResponse{} = response}, prepared, opts) do
    case acquire_subscription_slot(opts, response.subscription) do
      :ok ->
        case response.keepalive_ms do
          :infinity -> response
          _default -> %{response | keepalive_ms: opts.subscription_keepalive_ms}
        end

      {:error, :exhausted} ->
        :ok = Subscription.close(response.subscription, {:error, :overloaded})

        StreamableHTTP.reject(
          opts.runtime,
          prepared,
          Error.internal("Server subscription capacity exhausted"),
          503
        )

      {:error, {:executor_unavailable, reason}} ->
        :ok = Subscription.close(response.subscription, {:error, :executor_unavailable})

        StreamableHTTP.reject(
          opts.runtime,
          prepared,
          Error.internal("Request executor unavailable", reason),
          500
        )
    end
  end

  defp execution_response(:queue_timed_out, prepared, opts) do
    StreamableHTTP.reject(
      opts.runtime,
      prepared,
      Error.internal("Request expired in the execution queue"),
      504
    )
  end

  defp execution_response({:timed_out, _timeout}, prepared, opts) do
    StreamableHTTP.reject(
      opts.runtime,
      prepared,
      Error.internal("Request execution timed out"),
      504
    )
  end

  defp execution_response({:failed, reason}, prepared, opts) do
    StreamableHTTP.reject(
      opts.runtime,
      prepared,
      Error.internal("Request worker failed", reason),
      500
    )
  end

  # Matches the Plug adapter. After a disconnect the write simply fails.
  defp execution_response({:cancelled, _reason}, _prepared, _opts), do: %Response{status: 204}

  defp execution_response(_invalid, prepared, opts) do
    StreamableHTTP.reject(
      opts.runtime,
      prepared,
      Error.internal("Request worker returned an invalid result"),
      500
    )
  end

  defp read_request(socket, peer, connection_ref, buffer, opts) do
    with {:ok, head, rest} <- recv_head(socket, buffer, opts),
         ungated_body_deadline = System.monotonic_time(:millisecond) + opts.body_timeout,
         {:ok, method, target, headers} <- parse_head(head),
         request = %Request{
           method: method,
           path: request_path(target),
           headers: headers,
           body: "",
           peer: peer,
           connection_ref: connection_ref
         },
         :ok <- check_card(request, opts),
         {:ok, content_length} <- content_length(method, headers, opts.max_body_bytes),
         {:ok, auth} <- check_request_gate(request, opts.request_gate, opts.request_gate_timeout),
         body_deadline =
           if(opts.request_gate,
             do: System.monotonic_time(:millisecond) + opts.body_timeout,
             else: ungated_body_deadline
           ),
         {:ok, body, leftover} <- recv_body(socket, rest, content_length, body_deadline, opts) do
      {:ok, %{request | body: body}, auth, leftover, persistent?(head, headers)}
    else
      {:response, %Response{} = response} ->
        {:response, response}

      {:error, status, message} ->
        {:response, basic_error(status, message)}

      {:error, :draining} ->
        {:response, basic_error(503, "Server is shutting down", -32_603)}

      {:error, _socket_reason} ->
        {:response, basic_error(400, "Failed to read HTTP request")}
    end
  end

  defp check_card(%Request{path: path} = request, %{server_card: %{path: path} = card} = opts),
    do: {:response, Card.respond(request, card, opts.adapter_opts)}

  defp check_card(_request, _opts), do: :ok

  defp check_request_gate(_request, nil, _timeout), do: {:ok, nil}

  defp check_request_gate(request, {module, state}, timeout) do
    result =
      [request]
      |> Task.async_stream(&module.check(&1, state), timeout: timeout, on_timeout: :kill_task)
      |> Enum.at(0)

    case result do
      {:ok, {:ok, auth}} ->
        {:ok, auth}

      {:ok, {:response, %Response{} = response}} ->
        if valid_gate_response?(response, request.method),
          do: {:response, response},
          else: {:response, basic_error(500, "Request gate returned an invalid response")}

      {:exit, :timeout} ->
        {:response, basic_error(504, "Request gate timed out")}

      {:exit, _reason} ->
        {:response, basic_error(500, "Request gate failed")}

      _invalid ->
        {:response, basic_error(500, "Request gate returned an invalid result")}
    end
  rescue
    _exception -> {:response, basic_error(500, "Request gate failed")}
  end

  defp valid_gate_response?(%Response{status: status, headers: headers, body: body}, method)
       when is_integer(status) and status in 100..599 and is_list(headers) and is_binary(body) do
    Enum.all?(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        Regex.match?(@header_name_pattern, name) and valid_gate_header_value?(value)

      _invalid ->
        false
    end) and valid_gate_content_length?(headers, body, method)
  end

  defp valid_gate_response?(_response, _method), do: false

  defp valid_gate_header_value?(value) do
    value
    |> :binary.bin_to_list()
    |> Enum.all?(fn byte -> byte == 9 or byte in 32..126 or byte in 128..255 end)
  end

  defp valid_gate_content_length?(headers, body, method) do
    case response_header_values(headers, "content-length") do
      [] -> true
      [value] when method == "HEAD" -> valid_content_length?(value)
      [value] -> value == Integer.to_string(byte_size(body))
      _duplicates -> false
    end
  end

  defp valid_content_length?(value) do
    case Integer.parse(value) do
      {length, ""} when length >= 0 -> true
      _invalid -> false
    end
  end

  defp recv_head(socket, acc, opts) do
    case :binary.match(acc, "\r\n\r\n") do
      {index, 4} when index + 4 > opts.max_header_bytes ->
        {:error, 431, "HTTP request headers are too large"}

      {index, 4} ->
        head = binary_part(acc, 0, index)
        rest_start = index + 4
        rest = binary_part(acc, rest_start, byte_size(acc) - rest_start)
        {:ok, head, rest}

      :nomatch when byte_size(acc) > opts.max_header_bytes ->
        {:error, 431, "HTTP request headers are too large"}

      :nomatch ->
        with {:ok, chunk} <- recv_head_chunk(socket, opts) do
          recv_head(socket, acc <> chunk, opts)
        end
    end
  end

  # The head deadline covers the whole head, so a client cannot extend it by
  # sending one byte per `:read_timeout`.
  defp recv_head_chunk(socket, opts) do
    remaining = opts.head_deadline - System.monotonic_time(:millisecond)

    if remaining > 0,
      do: recv_chunk(socket, min(remaining, opts.read_timeout), opts.server_ref),
      else: {:error, :timeout}
  end

  # Request reads are active-once rather than blocking `recv` calls, so the
  # drain signal reaches a connection whose request has not fully arrived.
  defp recv_chunk(socket, timeout, server_ref) do
    case arm_socket(socket) do
      :ok -> await_chunk(socket, timeout, server_ref)
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_chunk(socket, timeout, server_ref) do
    receive do
      {:tcp, ^socket, data} -> {:ok, data}
      {:tcp_closed, ^socket} -> {:error, :closed}
      {:tcp_error, ^socket, reason} -> {:error, reason}
      {:mcp_http_drain, ^server_ref} -> {:error, :draining}
    after
      timeout -> disarm_socket(socket)
    end
  end

  # Data that arrived as the timer fired is still a completed read.
  defp disarm_socket(socket) do
    _result = :inet.setopts(socket, active: false)

    receive do
      {:tcp, ^socket, data} -> {:ok, data}
    after
      0 -> {:error, :timeout}
    end
  end

  @doc false
  # Parses a request head, without its final blank line, into the method,
  # target, headers, and body length, or a 4xx status and message. The
  # property tests call it directly, because a raise here reaches the peer only
  # as a closed connection.
  @spec parse_request_head(binary(), non_neg_integer()) ::
          {:ok, String.t(), String.t(), [{String.t(), String.t()}], non_neg_integer()}
          | {:error, 400..499, String.t()}
  def parse_request_head(head, max_body_bytes) do
    with {:ok, method, target, headers} <- parse_head(head),
         {:ok, content_length} <- content_length(method, headers, max_body_bytes) do
      {:ok, method, target, headers, content_length}
    end
  end

  defp parse_head(head) do
    case :binary.split(head, "\r\n", [:global]) do
      [request_line | header_lines] ->
        with {:ok, method, target} <- parse_request_line(request_line),
             {:ok, headers} <- parse_headers(header_lines) do
          {:ok, method, target, headers}
        end

      _invalid ->
        {:error, 400, "Malformed HTTP request"}
    end
  end

  defp parse_request_line(line) do
    case String.split(line, " ", trim: true) do
      [method, target, version] when version in ["HTTP/1.1", "HTTP/1.0"] ->
        {:ok, String.upcase(method), target}

      _invalid ->
        {:error, 400, "Malformed HTTP request line"}
    end
  end

  defp parse_headers(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, headers} ->
      case :binary.split(line, ":") do
        [name, value] when byte_size(name) > 0 ->
          normalized_name = name |> String.trim() |> String.downcase()
          normalized_value = String.trim(value)
          {:cont, {:ok, [{normalized_name, normalized_value} | headers]}}

        _invalid ->
          {:halt, {:error, 400, "Malformed HTTP header"}}
      end
    end)
    |> case do
      {:ok, headers} -> {:ok, Enum.reverse(headers)}
      error -> error
    end
  end

  defp content_length("POST", headers, max_body_bytes) do
    case header_values(headers, "content-length") do
      [value] -> parse_content_length(value, max_body_bytes)
      [] -> {:error, 411, "Content-Length is required"}
      _duplicates -> {:error, 400, "Repeated Content-Length header"}
    end
  end

  defp content_length(_method, headers, max_body_bytes) do
    case header_values(headers, "content-length") do
      [] -> {:ok, 0}
      [value] -> parse_content_length(value, max_body_bytes)
      _duplicates -> {:error, 400, "Repeated Content-Length header"}
    end
  end

  defp parse_content_length(value, max_body_bytes) do
    case Integer.parse(value) do
      {length, ""} when length >= 0 and length <= max_body_bytes ->
        {:ok, length}

      {length, ""} when length > max_body_bytes ->
        {:error, 413, "HTTP request body is too large"}

      _invalid ->
        {:error, 400, "Invalid Content-Length header"}
    end
  end

  defp recv_body(_socket, acc, length, _deadline, _opts) when byte_size(acc) >= length,
    do: {:ok, binary_part(acc, 0, length), binary_part(acc, length, byte_size(acc) - length)}

  # Each read returns whatever has arrived, so `:read_timeout` bounds each read
  # and the body deadline bounds the whole body, as for the head.
  defp recv_body(socket, acc, length, deadline, opts) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      with {:ok, chunk} <- recv_chunk(socket, min(remaining, opts.read_timeout), opts.server_ref) do
        recv_body(socket, acc <> chunk, length, deadline, opts)
      end
    else
      {:error, :timeout}
    end
  end

  # HTTP/1.1 is persistent unless the client sends `Connection: close`;
  # HTTP/1.0 is never treated as persistent.
  defp persistent?(head, headers) do
    [request_line | _lines] = :binary.split(head, "\r\n")

    String.ends_with?(request_line, "HTTP/1.1") and
      not Enum.any?(header_values(headers, "connection"), fn value ->
        value
        |> String.downcase()
        |> String.split(",")
        |> Enum.any?(&(String.trim(&1) == "close"))
      end)
  end

  defp validate_endpoint(%Request{path: path}, path), do: :ok
  defp validate_endpoint(%Request{}, _configured), do: {:response, %Response{status: 404}}

  defp request_path(target) do
    target
    |> String.split("?", parts: 2)
    |> hd()
  end

  defp send_response(socket, %Response{} = response, keep?) do
    body = response.body

    length_header =
      if response.status not in [204, 304] and
           response_header_values(response.headers, "content-length") == [],
         do: [{"content-length", Integer.to_string(byte_size(body))}],
         else: []

    connection = if keep?, do: "keep-alive", else: "close"
    headers = response.headers ++ length_header ++ [{"connection", connection}]

    lines =
      Enum.map(headers, fn {name, value} ->
        [canonical_header_name(name), ": ", value, "\r\n"]
      end)

    :gen_tcp.send(socket, [
      "HTTP/1.1 ",
      Integer.to_string(response.status),
      " ",
      reason_phrase(response.status),
      "\r\n",
      lines,
      "\r\n",
      body
    ])
  end

  defp maybe_send_response(socket, %Response{} = response, _opts, keep?),
    do: send_response(socket, response, keep?)

  defp maybe_send_response(socket, {:standalone, session}, opts, _keep?) do
    serve_standalone(socket, session, :legacy, opts)
  end

  defp maybe_send_response(socket, {:standalone, session, cursor}, opts, _keep?) do
    serve_standalone(socket, session, cursor, opts)
  end

  defp maybe_send_response(_socket, _cancelled, _opts, _keep?), do: :ok

  # The session's standalone stream: list changes and resource updates, one
  # event at a time, each acknowledged to the session once written.
  defp serve_standalone(socket, %Session{pid: pid}, cursor, opts) do
    case StreamableHTTP.attach_standalone(pid, cursor) do
      {:ok, frames} ->
        monitor = Process.monitor(pid)

        with :ok <- maybe_start_progress(socket, false),
             :ok <- arm_socket(socket),
             :ok <- send_replay(socket, frames) do
          stream_standalone(socket, pid, monitor, opts)
        end

      {:error, :conflict} ->
        send_response(
          socket,
          basic_error(409, "The session already has a standalone stream"),
          false
        )

      {:error, :closed} ->
        send_response(socket, basic_error(404, "Session not found", -32_001), false)

      {:error, :cursor_unavailable} ->
        response = basic_error(410, "Event cursor unavailable")
        response = update_in(response.headers, &[{"cache-control", "no-store"} | &1])
        send_response(socket, response, false)
    end
  end

  defp send_replay(socket, frames) do
    Enum.reduce_while(frames, :ok, fn frame, :ok ->
      case :gen_tcp.send(socket, StreamableHTTP.replay_frame(frame)) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp stream_standalone(socket, pid, monitor, opts) do
    server_ref = opts.server_ref

    receive do
      {:mcp_session_message, ^pid, ref, message} ->
        result = send_sse_message(socket, message)
        standalone_written(result, socket, pid, ref, monitor, opts)

      {:mcp_session_event, ^pid, ref, frame} ->
        result = :gen_tcp.send(socket, StreamableHTTP.replay_frame(frame))
        standalone_written(result, socket, pid, ref, monitor, opts)

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :ok

      {:tcp, ^socket, _unexpected_data} ->
        if arm_socket(socket) == :ok, do: stream_standalone(socket, pid, monitor, opts), else: :ok

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _reason} ->
        :ok

      {:mcp_http_drain, ^server_ref} ->
        :ok
    after
      opts.subscription_keepalive_ms ->
        case :gen_tcp.send(socket, ": keepalive\r\n\r\n") do
          :ok -> stream_standalone(socket, pid, monitor, opts)
          {:error, _reason} -> :ok
        end
    end
  end

  defp standalone_written(result, socket, pid, ref, monitor, opts) do
    send(pid, {:mcp_session_written, ref, result})
    if result == :ok, do: stream_standalone(socket, pid, monitor, opts), else: :ok
  end

  defp serve_subscription(
         socket,
         %StreamResponse{subscription: subscription} = response,
         {worker, monitor},
         server_ref,
         response_started?
       ) do
    case Subscription.acknowledgement(subscription) do
      {:ok, acknowledgement} ->
        with :ok <- start_subscription_response(socket, response, response_started?),
             :ok <- send_sse_message(socket, acknowledgement),
             :ok <- arm_socket(socket) do
          :ok = Subscription.continue(worker)
          stream = %{keepalive_ms: response.keepalive_ms, server_ref: server_ref}
          stream_subscription(socket, subscription, worker, monitor, stream)
        else
          # Each step is a socket operation, so a failure here means the
          # client went away. A client that closes right after reading the
          # acknowledgement can fail `setopts` with `:einval` before
          # `tcp_closed` arrives.
          {:error, reason} ->
            stop_subscription(subscription, worker, monitor, {:disconnected, reason})
        end

      {:error, reason} ->
        stop_subscription(subscription, worker, monitor, {:error, reason})
    end
  end

  defp start_subscription_response(_socket, _response, true), do: :ok

  defp start_subscription_response(socket, response, false),
    do: send_stream_headers(socket, response)

  defp stream_subscription(socket, subscription, worker, monitor, stream) do
    server_ref = stream.server_ref

    receive do
      {:mcp_subscription, ^worker, outcome} ->
        handle_stream_outcome(socket, subscription, worker, monitor, stream, outcome)

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        _send_result = send_sse_message(socket, Subscription.failure(subscription, reason))
        :ok = Subscription.close(subscription, {:error, reason})

      {:tcp_closed, ^socket} ->
        stop_subscription(subscription, worker, monitor, :disconnected)

      {:tcp_error, ^socket, reason} ->
        stop_subscription(subscription, worker, monitor, {:disconnected, reason})

      {:tcp, ^socket, _unexpected_data} ->
        continue_stream(arm_socket(socket), socket, subscription, worker, monitor, stream)

      {:mcp_http_drain, ^server_ref} ->
        _send_result = send_subscription_completion(socket, subscription)
        stop_subscription(subscription, worker, monitor, :shutdown)
    after
      stream.keepalive_ms ->
        result = :gen_tcp.send(socket, ": keepalive\r\n\r\n")
        continue_stream(result, socket, subscription, worker, monitor, stream)
    end
  end

  defp handle_stream_outcome(socket, subscription, worker, monitor, stream, {:ok, notification}) do
    result = send_sse_message(socket, notification)
    continue_source(result, socket, subscription, worker, monitor, stream)
  end

  defp handle_stream_outcome(socket, subscription, worker, monitor, stream, :drop) do
    continue_source(:ok, socket, subscription, worker, monitor, stream)
  end

  defp handle_stream_outcome(
         socket,
         subscription,
         worker,
         monitor,
         _stream,
         :closed
       ) do
    _send_result = send_subscription_completion(socket, subscription)
    stop_subscription(subscription, worker, monitor, :complete)
  end

  defp handle_stream_outcome(
         socket,
         subscription,
         worker,
         monitor,
         _stream,
         {:error, reason}
       ) do
    _send_result = send_sse_message(socket, Subscription.failure(subscription, reason))
    stop_subscription(subscription, worker, monitor, {:error, reason})
  end

  defp continue_source(:ok, socket, subscription, worker, monitor, stream) do
    :ok = Subscription.continue(worker)
    stream_subscription(socket, subscription, worker, monitor, stream)
  end

  defp continue_source({:error, reason}, _socket, subscription, worker, monitor, _stream) do
    stop_subscription(subscription, worker, monitor, {:disconnected, reason})
  end

  defp continue_stream(:ok, socket, subscription, worker, monitor, stream) do
    stream_subscription(socket, subscription, worker, monitor, stream)
  end

  defp continue_stream({:error, reason}, _socket, subscription, worker, monitor, _stream) do
    stop_subscription(subscription, worker, monitor, {:disconnected, reason})
  end

  defp send_subscription_completion(socket, subscription) do
    case Subscription.completion(subscription) do
      {:ok, completion} -> send_sse_message(socket, completion)
      {:error, error} -> send_sse_message(socket, Subscription.failure(subscription, error))
    end
  end

  defp stop_subscription(subscription, worker, monitor, reason) do
    :ok = Subscription.close(subscription, reason)
    :ok = Subscription.stop_worker(worker, monitor)
    :ok
  end

  defp send_stream_headers(socket, %StreamResponse{} = response) do
    send_stream_headers(socket, response.status, response.headers)
  end

  defp send_stream_headers(socket, status, headers) do
    headers = headers ++ [{"connection", "close"}]

    lines =
      Enum.map(headers, fn {name, value} ->
        [canonical_header_name(name), ": ", value, "\r\n"]
      end)

    :gen_tcp.send(socket, [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\n",
      lines,
      "\r\n"
    ])
  end

  defp send_sse_message(socket, message) when is_map(message) do
    :gen_tcp.send(socket, ["data: ", JSON.encode!(message), "\r\n\r\n"])
  end

  defp arm_socket(socket), do: :inet.setopts(socket, active: :once)

  defp basic_error(status, message, code \\ -32_600) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => nil,
      "error" => %{"code" => code, "message" => message}
    }

    headers = if status == 405, do: [{"allow", "POST"}], else: []

    %Response{
      status: status,
      headers: [{"content-type", "application/json"} | headers],
      body: JSON.encode!(body)
    }
  end

  defp canonical_header_name(name) do
    name
    |> String.split("-")
    |> Enum.map_join("-", &String.capitalize/1)
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(202), do: "Accepted"
  defp reason_phrase(204), do: "No Content"
  defp reason_phrase(304), do: "Not Modified"
  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(405), do: "Method Not Allowed"
  defp reason_phrase(406), do: "Not Acceptable"
  defp reason_phrase(411), do: "Length Required"
  defp reason_phrase(413), do: "Content Too Large"
  defp reason_phrase(409), do: "Conflict"
  defp reason_phrase(410), do: "Gone"
  defp reason_phrase(415), do: "Unsupported Media Type"
  defp reason_phrase(431), do: "Request Header Fields Too Large"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(503), do: "Service Unavailable"
  defp reason_phrase(504), do: "Gateway Timeout"
  defp reason_phrase(_status), do: "Response"

  defp header_values(headers, name) do
    wanted = String.downcase(name)
    for {^wanted, value} <- headers, do: value
  end

  defp response_header_values(headers, name) do
    wanted = String.downcase(name)
    for {header_name, value} <- headers, String.downcase(header_name) == wanted, do: value
  end

  defp peer_name(socket) do
    case :inet.peername(socket) do
      {:ok, peer} -> peer
      {:error, _reason} -> nil
    end
  end

  defp submit_execution(executor, key, work, timeout) do
    Executor.submit(executor, key, work, timeout: timeout)
  catch
    :exit, reason -> {:error, {:executor_unavailable, reason}}
  end

  # The connection process holds the slot, so the executor returns it when the
  # connection ends, whether the stream completed, the client left, or the
  # process crashed.
  defp subscription_slot(opts),
    do: {opts.executor, {__MODULE__, opts.server_ref}, opts.max_subscriptions}

  defp acquire_subscription_slot(_opts, %Subscription{slot_reservation: {executor, _reference}})
       when is_pid(executor),
       do: :ok

  defp acquire_subscription_slot(opts, _subscription) do
    {executor, pool, limit} = subscription_slot(opts)
    Executor.acquire_slot(executor, pool, limit)
  catch
    :exit, reason -> {:error, {:executor_unavailable, reason}}
  end

  defp request_timeout!(:default), do: @default_request_timeout

  defp request_timeout!(timeout)
       when timeout == :infinity or (is_integer(timeout) and timeout >= 0),
       do: timeout

  defp request_timeout!(_invalid),
    do: raise(ArgumentError, ":request_timeout must be non-negative, :default, or :infinity")

  defp cancel_execution(executor, key, reason, sink) do
    # Executor cancellation can kill the worker before this call returns. Close
    # the transport-owned sink first; worker :kill bypasses its try/after.
    :ok = Progress.close(sink)
    _result = Executor.cancel(executor, key, reason)
    nil
  catch
    :exit, _exit_reason -> nil
  end

  defp start_executor(opts) do
    case Keyword.get(opts, :executor) do
      executor when is_pid(executor) ->
        {:ok, executor, false}

      nil ->
        with {:ok, executor} <- Executor.start_link(executor_options(opts)) do
          {:ok, executor, true}
        end

      _invalid ->
        {:error, :invalid_executor}
    end
  end

  defp executor_options(opts) do
    options = Keyword.take(opts, [:max_concurrency, :max_queue, :max_queue_wait])

    case Keyword.get(opts, :request_timeout, :default) do
      :default -> options
      timeout -> Keyword.put(options, :default_timeout, timeout)
    end
  end

  defp stop_executor(executor) do
    if Process.alive?(executor), do: GenServer.stop(executor, :normal)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp start_sessions(false), do: {:ok, nil}
  defp start_sessions(nil), do: {:ok, nil}
  defp start_sessions(true), do: start_sessions([])

  defp start_sessions(opts) when is_list(opts) do
    if Keyword.has_key?(opts, :name),
      do: raise(ArgumentError, ":sessions options cannot include :name"),
      else: SessionManager.start_link(opts)
  end

  defp start_sessions(_invalid),
    do: raise(ArgumentError, ":sessions must be a boolean or a keyword list")

  defp normalize_ip(ip) when is_tuple(ip), do: ip

  defp normalize_ip(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, parsed} -> parsed
      {:error, _reason} -> raise ArgumentError, ":ip must be a valid IP address"
    end
  end

  defp normalize_ip(_invalid), do: raise(ArgumentError, ":ip must be an IP tuple or string")

  defp warn_on_public_bind(ip, port) do
    unless loopback?(ip) do
      host = ip |> :inet.ntoa() |> to_string() |> bracket_ipv6()

      Logger.warning(
        "Native HTTP listener bound to non-loopback address #{host}:#{port}. " <>
          "It serves plaintext HTTP. Bind to loopback behind a TLS reverse proxy, " <>
          "or use an HTTP server with TLS. Configure :request_gate or a Plug " <>
          "pipeline with Snodo.Transport.Plug for authentication."
      )
    end
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_ip), do: false

  defp validate_port!(port) when is_integer(port) and port in 0..65_535, do: :ok
  defp validate_port!(_port), do: raise(ArgumentError, ":port must be an integer from 0 to 65535")

  defp validate_path!("/" <> _rest = path), do: path
  defp validate_path!(_path), do: raise(ArgumentError, ":path must begin with /")

  defp request_gate!(nil, _path), do: nil

  defp request_gate!({module, gate_opts}, path) when is_atom(module) and is_list(gate_opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :init, 2) and
         function_exported?(module, :check, 2) do
      {module, module.init(gate_opts, %{path: path})}
    else
      raise ArgumentError, ":request_gate module must implement init/2 and check/2"
    end
  end

  defp request_gate!(_invalid, _path),
    do: raise(ArgumentError, ":request_gate must be {module, options}")

  defp bracket_ipv6(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  defp positive_option!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 -> value
      _invalid -> raise ArgumentError, "#{inspect(key)} must be a positive integer"
    end
  end

  defp validate_keepalive!(value) when is_integer(value) and value > 0, do: value

  defp validate_keepalive!(_invalid) do
    raise ArgumentError, ":subscription_keepalive_ms must be a positive integer"
  end
end
