defmodule Snodo.Client.Stdio do
  @moduledoc """
  Stdio transport for `Snodo.Client.connect({:stdio, command, args}, opts)`.

  A process owns a `Port` running `command`. It writes one JSON-RPC message per
  line to the server's stdin and reads newline-delimited messages from its
  stdout. The server's stderr is not captured. Responses are correlated by ID,
  so any number of processes can share one client and have requests in flight
  at once.

  Options:

    * `:env` - extra environment variables, as `{name, value}` string pairs.
      A `nil` value unsets the variable.
    * `:cd` - the working directory for the command.
    * `:max_line_bytes` - the largest response line to accept, default 16 MiB.
      The rest of a longer line is discarded as it arrives, so the request it
      answered times out; later responses are unaffected.
    * `:on_server_request` - a function of one argument that answers a
      request the server sends to the client, as `Snodo.Client.Transport`
      describes. The connection process runs it in a linked process, one per
      request, and writes the response it returns; a function that raises is
      answered with -32603. `Snodo.Client` always supplies it, whatever the
      negotiated version. A caller that uses this transport directly without
      it gets -32601 for every server-to-client request.
    * `:max_server_requests` - the most server-to-client requests whose
      handlers run at once, default 16. A request over the limit is answered
      with -32603 without running the handler.

  The connection process monitors the process that called `connect/2` and
  closes when it exits. An exit signal from another process, such as
  `Process.exit(pid, :shutdown)`, stops it with that reason. When a request times out, the transport answers the
  caller with a -32001 error and sends the server `notifications/cancelled` for
  that request ID. When the server exits, or closes its stdin so that a write
  to it fails, requests in flight and later requests fail with -32000.
  `notify/3` writes a notification and returns once the line is in the port.
  When the connection stops, through `close/1` or the owner's exit, handlers
  still running for server-to-client requests are killed and their answers
  are not sent.

  A `notifications/progress` whose token belongs to a request made with
  `progress:` is forwarded to the process waiting on that request, which calls
  the progress function; with `reset_timeout_on_progress: true` the connection
  process also restarts the request's timer. Other server notifications are
  dropped. If the progress function raises, the request is cancelled on the
  server.

  A `notifications/message` carries no request ID, so it goes to one of the
  requests in flight that were made with `on_log:`, and the process waiting
  on it calls the log function. With several such requests in flight, that
  need not be the request whose handler logged. A message that arrives while
  no such request is in flight is dropped.

  Core subscriptions and extension request streams share the connection
  with ordinary requests. The connection process correlates
  the acknowledgement, the events, and the terminal response by the
  subscription ID (the request ID, carried in each notification's
  `_meta["io.modelcontextprotocol/subscriptionId"]`), delivers the events to
  the owner (see `Snodo.Client.Subscription`), and monitors the owner. Closing
  the subscription, or the owner's exit, sends `notifications/cancelled` for
  the request. When the server exits or closes its stdin, or `close/1` stops
  the connection, open subscriptions end with a -32000 error.

  `close/1` closes the server's stdin. An MCP stdio server exits at EOF after
  finishing admitted requests; this transport does not signal or kill it.
  """

  @behaviour Snodo.Client.Transport
  use GenServer

  alias Snodo.Client.Deadline
  alias Snodo.Client.Response
  alias Snodo.Client.Subscription.Buffer
  alias Snodo.Client.Transport
  alias Snodo.Error
  alias Snodo.Transport.Stdio.Framing

  @line_bytes 65_536
  @default_max_line_bytes 16 * 1024 * 1024
  @default_max_server_requests 16
  @subscription_id_key "io.modelcontextprotocol/subscriptionId"
  @acknowledgement "notifications/subscriptions/acknowledged"
  @closed_by_client "Closed by the client"

  @impl Transport
  def connect({command, args}, opts) when is_binary(command) and is_list(args) do
    max_line_bytes =
      positive_integer!(opts, :max_line_bytes, @default_max_line_bytes)

    max_server_requests =
      positive_integer!(opts, :max_server_requests, @default_max_server_requests)

    responder = Keyword.get(opts, :on_server_request)

    unless is_nil(responder) or is_function(responder, 1) do
      raise ArgumentError, ":on_server_request must be a function of one argument"
    end

    with {:ok, executable} <- find_executable(command) do
      port_options = port_options(args, opts)
      responder = responder && {responder, max_server_requests}
      init_arg = {executable, port_options, self(), max_line_bytes, responder}

      case GenServer.start(__MODULE__, init_arg) do
        {:ok, pid} -> {:ok, pid}
        {:error, %Error{} = error} -> {:error, error}
      end
    end
  end

  defp positive_integer!(opts, option, default) do
    case Keyword.get(opts, option, default) do
      value when is_integer(value) and value > 0 -> value
      _other -> raise ArgumentError, "#{inspect(option)} must be a positive integer"
    end
  end

  # The caller waits for its response in its own receive loop rather than in
  # GenServer.call, so that it can run the progress function as notifications
  # arrive. Replies go to a process alias, which is removed when the request
  # returns, so a late message cannot reach the caller's mailbox.
  @impl Transport
  def request(pid, message, opts) when is_pid(pid) and is_map(message) do
    callbacks = {Keyword.get(opts, :on_progress), Keyword.get(opts, :on_log)}
    reply_to = Process.alias()
    monitor = Process.monitor(pid)

    try do
      case submit(pid, {:request, message, reply_to, opts}) do
        :ok -> await(pid, message["id"], reply_to, monitor, callbacks)
        {:error, %Error{}} = error -> error
      end
    after
      Process.unalias(reply_to)
      Process.demonitor(monitor, [:flush])
    end
  end

  # The acknowledgement is awaited the way a response is. Once it arrives the
  # connection process delivers the stream to the owner on its own.
  @impl Transport
  def listen(pid, message, opts) when is_pid(pid) and is_map(message) do
    open_stream(pid, message, Keyword.put(opts, :decode, &decode_listen_frame/3))
  end

  @impl Transport
  def open_stream(pid, message, opts) when is_pid(pid) and is_map(message) do
    reply_to = Process.alias()
    monitor = Process.monitor(pid)

    try do
      case submit(pid, {:open_stream, message, reply_to, opts}) do
        :ok ->
          receive do
            {^reply_to, {:acknowledged, accepted}} ->
              {:ok, accepted, pid}

            {^reply_to, {:response, {:error, %Error{} = error}}} ->
              {:error, error}

            {:DOWN, ^monitor, :process, _pid, reason} ->
              {:error, Transport.connection_error("The stdio connection is closed", reason)}
          end

        {:error, %Error{}} = error ->
          error
      end
    after
      Process.unalias(reply_to)
      Process.demonitor(monitor, [:flush])
    end
  end

  @impl Transport
  def notify(pid, message, _opts) when is_pid(pid) and is_map(message) do
    GenServer.call(pid, {:notify, message}, :infinity)
  catch
    :exit, reason ->
      {:error, Transport.connection_error("The stdio connection is closed", reason)}
  end

  @impl Transport
  def close(pid) when is_pid(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init({executable, port_options, owner, max_line_bytes, responder}) do
    # Handlers for server-to-client requests are linked, so a connection that
    # is killed takes them with it. A connection that stops with :normal would
    # not, so it traps exits, tracks the handlers, and kills them in
    # terminate/2.
    Process.flag(:trap_exit, true)
    port = Port.open({:spawn_executable, executable}, port_options)

    {:ok,
     %{
       port: port,
       owner: Process.monitor(owner),
       pending: %{},
       tokens: %{},
       callers: %{},
       subscriptions: %{},
       subscription_refs: %{},
       subscription_owners: %{},
       buffer: [],
       buffer_bytes: 0,
       discarding?: false,
       max_line_bytes: max_line_bytes,
       responder: responder,
       handlers: %{},
       closed: nil
     }}
  rescue
    exception ->
      {:stop, Transport.connection_error("Could not start the stdio server", exception)}
  end

  @impl GenServer
  def handle_call({:request, _message, _reply_to, _opts}, _from, %{closed: %Error{}} = state) do
    {:reply, {:error, state.closed}, state}
  end

  def handle_call({:notify, _message}, _from, %{closed: %Error{}} = state) do
    {:reply, {:error, state.closed}, state}
  end

  def handle_call({:notify, message}, _from, state) do
    {:reply, write(state.port, message), state}
  end

  def handle_call({:open_stream, _message, _reply_to, _opts}, _from, %{closed: %Error{}} = state) do
    {:reply, {:error, state.closed}, state}
  end

  def handle_call({:open_stream, %{"id" => id} = message, reply_to, opts}, _from, state) do
    case write(state.port, message) do
      :ok ->
        owner = Keyword.fetch!(opts, :owner)
        ref = Keyword.fetch!(opts, :ref)
        owner_monitor = Process.monitor(owner)

        entry = %{
          ref: ref,
          owner_monitor: owner_monitor,
          buffer: Buffer.new(owner, ref, opts),
          decode: Keyword.fetch!(opts, :decode),
          awaiting:
            start_timer(%{reply_to: reply_to, deadline: Deadline.new(opts)}, {:open_stream, id})
        }

        state =
          state
          |> put_in([:subscriptions, id], entry)
          |> put_in([:subscription_refs, ref], id)
          |> put_in([:subscription_owners, owner_monitor], id)

        {:reply, :ok, state}

      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  def handle_call({:mcp_client_close, ref}, _from, state) do
    case Map.fetch(state.subscription_refs, ref) do
      {:ok, id} -> {:reply, :ok, cancel_subscription(state, id)}
      :error -> {:reply, :ok, state}
    end
  end

  def handle_call({:request, %{"id" => id} = message, reply_to, opts}, {caller, _tag}, state) do
    case write(state.port, message) do
      :ok ->
        token =
          if Keyword.has_key?(opts, :on_progress),
            do: get_in(message, ["params", "_meta", "progressToken"])

        # A caller that exits will never read the answer, so the request is
        # cancelled then rather than left running until its timeout.
        monitor = Process.monitor(caller)

        entry =
          %{
            reply_to: reply_to,
            token: token,
            log?: Keyword.has_key?(opts, :on_log),
            deadline: Deadline.new(opts),
            monitor: monitor
          }
          |> start_timer(id)

        state = put_in(state, [:pending, id], entry)
        state = put_in(state, [:callers, monitor], id)
        state = if token, do: put_in(state, [:tokens, token], id), else: state
        {:reply, :ok, state}

      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  @impl GenServer
  def handle_cast({:abandon, id, reply_to}, state) do
    case state.pending do
      %{^id => %{reply_to: ^reply_to}} ->
        _result = write(state.port, cancellation(id, "The client stopped waiting"))
        {_entry, state} = pop_pending(state, id)
        {:noreply, state}

      _other ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, append(state, chunk)}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    state = append(state, chunk)
    line = IO.iodata_to_binary(state.buffer)
    discarded? = state.discarding?
    state = %{state | buffer: [], buffer_bytes: 0, discarding?: false}

    {:noreply, if(discarded?, do: state, else: handle_line(state, line))}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    error = Transport.connection_error("The stdio server exited", {:exit_status, status})
    {:noreply, server_gone(state, error)}
  end

  # The port itself failed, for example with :epipe when the server closed its
  # stdin, so no exit status follows. A port that closes after reporting the
  # exit status also exits, with :normal, and changes nothing.
  def handle_info({:EXIT, port, reason}, %{port: port, closed: nil} = state) do
    error = Transport.connection_error("The stdio server connection failed", {:port_exit, reason})
    {:noreply, server_gone(state, error)}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state), do: {:noreply, state}

  def handle_info({:request_timeout, {:open_stream, id}, tag}, state) do
    case state.subscriptions do
      %{^id => %{awaiting: %{timer: {_timer, ^tag}} = awaiting}} ->
        {:noreply, timeout_subscription(state, id, awaiting)}

      _other ->
        {:noreply, state}
    end
  end

  # A timer that was restarted may already have fired, so the tag must match.
  def handle_info({:request_timeout, id, tag}, state) do
    case state.pending do
      %{^id => %{timer: {_timer, ^tag}} = entry} ->
        deliver(entry, {:response, {:error, Deadline.error(entry.deadline)}})
        _result = write(state.port, cancellation(id, "Request timed out"))
        {_entry, state} = pop_pending(state, id)
        {:noreply, state}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:mcp_client_demand, ref, n}, state) when is_integer(n) and n > 0 do
    case Map.fetch(state.subscription_refs, ref) do
      {:ok, id} ->
        entry = Map.fetch!(state.subscriptions, id)
        {:noreply, put_subscription(state, id, %{entry | buffer: Buffer.demand(entry.buffer, n)})}

      :error ->
        {:noreply, state}
    end
  end

  # `Snodo.Client.Subscription.next/2` asks whether the stream is still here.
  # One that has ended has no entry, and the connection lives on, so the
  # answer is what an exited stream process gives over the other transports.
  def handle_info({:mcp_client_next, ref, reply_to}, state) when is_reference(reply_to) do
    unless is_map_key(state.subscription_refs, ref), do: send(reply_to, {reply_to, :ended})
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _owner, _reason}, %{owner: ref} = state) do
    {:stop, :normal, state}
  end

  # The answer to a server request, from the process that ran the responder.
  # After the server exited there is nowhere to write it.
  def handle_info({:server_response, response}, %{closed: nil} = state) do
    _result = write(state.port, response)
    {:noreply, state}
  end

  def handle_info({:server_response, _response}, state), do: {:noreply, state}

  def handle_info({:DOWN, monitor, :process, _caller, _reason}, state)
      when is_map_key(state.callers, monitor) do
    id = Map.fetch!(state.callers, monitor)

    _result =
      if is_nil(state.closed), do: write(state.port, cancellation(id, "The client exited"))

    {_entry, state} = pop_pending(state, id)
    {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _owner, _reason}, state)
      when is_map_key(state.subscription_owners, monitor) do
    {:noreply, cancel_subscription(state, Map.fetch!(state.subscription_owners, monitor))}
  end

  # A handler has finished, after sending its answer. One that was killed
  # from outside sent none, so the server is told it failed.
  def handle_info({:EXIT, pid, reason}, state) when is_map_key(state.handlers, pid) do
    {id, handlers} = Map.pop!(state.handlers, pid)

    _result =
      if reason != :normal and is_nil(state.closed),
        do: write(state.port, handler_failed(id, "exited: " <> inspect(reason)))

    {:noreply, %{state | handlers: handlers}}
  end

  # The connection traps exits only to clean up its handlers. An exit signal
  # from any other process stops it as it would stop a process that does not
  # trap exits, and a :normal one is ignored the same way.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    for {pid, _id} <- state.handlers, do: Process.exit(pid, :kill)
    if is_nil(state.closed), do: close_port(state.port)
    error = Transport.connection_error("The stdio connection is closed", :closed)

    for {_id, entry} <- state.subscriptions do
      if entry.awaiting, do: deliver(entry.awaiting, {:response, {:error, error}})
      _buffer = Buffer.abort(entry.buffer, {:error, error})
    end

    :ok
  end

  # Requests in flight and open subscriptions fail with `error`, and so does
  # every later request.
  defp server_gone(state, error) do
    for {_id, entry} <- state.pending do
      cancel_timer(entry)
      Process.demonitor(entry.monitor, [:flush])
      deliver(entry, {:response, {:error, error}})
    end

    state =
      Enum.reduce(Map.keys(state.subscriptions), state, fn id, state ->
        end_subscription(state, id, {:error, error})
      end)

    %{state | pending: %{}, tokens: %{}, callers: %{}, closed: error}
  end

  # Once a line passes the limit, its remaining chunks are dropped as they
  # arrive instead of being held until the newline.
  defp append(%{discarding?: true} = state, _chunk), do: state

  defp append(state, chunk) do
    bytes = state.buffer_bytes + byte_size(chunk)

    if bytes > state.max_line_bytes,
      do: %{state | buffer: [], buffer_bytes: 0, discarding?: true},
      else: %{state | buffer: [state.buffer, chunk], buffer_bytes: bytes}
  end

  defp handle_line(state, line) do
    case Framing.decode_line(line) do
      {:ok, %{"id" => id, "method" => method} = request} when is_binary(method) ->
        answer_server_request(state, id, request)

      {:ok, %{"id" => id} = response} when is_map_key(state.subscriptions, id) ->
        subscription_response(state, id, response)

      {:ok, %{"id" => id} = response} ->
        complete(state, id, response)

      {:ok,
       %{"method" => method, "params" => %{"_meta" => %{@subscription_id_key => id}}} =
           notification}
      when is_binary(method) and is_map_key(state.subscriptions, id) ->
        subscription_notification(state, id, notification)

      {:ok,
       %{"method" => "notifications/progress", "params" => %{"progressToken" => token} = params}}
      when is_map_key(state.tokens, token) ->
        progress(state, state.tokens[token], params)

      {:ok, %{"method" => "notifications/message", "params" => params}} when is_map(params) ->
        log(state, params)

      # Other notifications and lines that are not JSON-RPC are dropped.
      _other ->
        state
    end
  end

  # The responder runs a handler the application installed, so it runs in its
  # own process: a slow handler must not stall the reader, and one that raises
  # must not take the connection down. The server decides how many requests
  # it sends, so the number of handlers running at once is bounded.
  defp answer_server_request(%{responder: nil} = state, id, %{"method" => method}) do
    _result = write(state.port, method_not_found(id, method))
    state
  end

  defp answer_server_request(%{responder: {_responder, max}} = state, id, _request)
       when map_size(state.handlers) >= max do
    error = Error.internal("Too many server requests in flight (#{max})")
    _result = write(state.port, error_response(id, error))
    state
  end

  defp answer_server_request(%{responder: {responder, _max}} = state, id, request) do
    connection = self()

    pid =
      spawn_link(fn ->
        response =
          try do
            responder.(request)
          rescue
            exception -> handler_failed(id, Exception.message(exception))
          catch
            kind, reason -> handler_failed(id, Exception.format_banner(kind, reason))
          end

        send(connection, {:server_response, response})
      end)

    put_in(state, [:handlers, pid], id)
  end

  defp handler_failed(id, detail),
    do: error_response(id, Error.internal("Input handler failed: " <> detail))

  defp error_response(id, %Error{} = error),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => Error.to_json_rpc(error)}

  defp decode_listen_frame(:opening, _id, %{
         "method" => @acknowledgement,
         "params" => %{"notifications" => accepted}
       })
       when is_map(accepted),
       do: {:acknowledge, accepted}

  defp decode_listen_frame(:opening, _id, %{"method" => @acknowledgement, "params" => params}) do
    {:error,
     Transport.connection_error("The server sent an invalid subscription acknowledgement", params)}
  end

  defp decode_listen_frame(:open, _id, %{"method" => @acknowledgement}), do: :ignore

  defp decode_listen_frame(_phase, _id, %{"method" => method, "params" => params}),
    do: {:notification, method, params}

  defp subscription_notification(state, id, notification) do
    entry = Map.fetch!(state.subscriptions, id)

    cond do
      Buffer.terminal?(entry.buffer) ->
        state

      opening_expired?(entry.awaiting) ->
        timeout_subscription(state, id, entry.awaiting)

      true ->
        frame = decode_subscription_frame(entry, id, notification)

        if opening_expired?(entry.awaiting),
          do: timeout_subscription(state, id, entry.awaiting),
          else: subscription_frame(state, id, entry, frame)
    end
  end

  defp decode_subscription_frame(entry, id, notification) do
    phase = if entry.awaiting, do: :opening, else: :open
    entry.decode.(phase, id, notification)
  catch
    kind, reason ->
      {:error, Transport.connection_error("The stdio stream decoder failed", {kind, reason})}
  end

  defp subscription_frame(state, _id, _entry, :ignore), do: state

  defp subscription_frame(state, id, %{awaiting: awaiting} = entry, {:acknowledge, accepted})
       when not is_nil(awaiting) and is_map(accepted) do
    cancel_timer(awaiting)
    deliver(awaiting, {:acknowledged, accepted})
    put_subscription(state, id, %{entry | awaiting: nil})
  end

  defp subscription_frame(state, id, entry, {:notification, method, params} = frame)
       when is_binary(method) and is_map(params) do
    put_subscription(state, id, %{entry | buffer: Buffer.push(entry.buffer, frame)})
  end

  defp subscription_frame(state, id, _entry, {:terminate, method, params, %Error{} = error})
       when is_binary(method) and is_map(params) do
    end_subscription(state, id, {:error, error}, {:notification, method, params})
  end

  defp subscription_frame(state, id, entry, {:error, %Error{} = error}) do
    reason = if entry.awaiting, do: "Invalid acknowledgement", else: "Invalid subscription frame"
    _result = write(state.port, cancellation(id, reason))
    end_subscription(state, id, {:error, error})
  end

  defp subscription_frame(state, id, entry, other) do
    error =
      Transport.connection_error("The extension decoder returned an invalid stream frame", other)

    subscription_frame(state, id, entry, {:error, error})
  end

  defp opening_expired?(nil), do: false

  defp opening_expired?(%{deadline: deadline}), do: Deadline.remaining(deadline) == 0

  defp timeout_subscription(state, id, awaiting) do
    cancel_timer(awaiting)
    deliver(awaiting, {:response, {:error, Deadline.error(awaiting.deadline)}})
    _result = write(state.port, cancellation(id, "Request timed out"))
    remove_subscription(state, id)
  end

  defp subscription_response(state, id, response) do
    %{awaiting: awaiting} = Map.fetch!(state.subscriptions, id)

    if opening_expired?(awaiting) do
      timeout_subscription(state, id, awaiting)
    else
      reason =
        case {awaiting, Response.terminal(response)} do
          {%{}, :complete} ->
            error =
              Transport.connection_error(
                "The server ended the subscription before acknowledging it",
                response
              )

            {:error, error}

          {_awaiting, reason} ->
            reason
        end

      end_subscription(state, id, reason)
    end
  end

  # The server has finished; the entry stays until the owner has taken the
  # queued events and the terminal message.
  defp end_subscription(state, id, close_reason, notification \\ nil) do
    entry = Map.fetch!(state.subscriptions, id)

    if entry.awaiting do
      cancel_timer(entry.awaiting)
      deliver(entry.awaiting, {:response, {:error, closed_before_acknowledgement(close_reason)}})
      remove_subscription(state, id)
    else
      buffer = Buffer.close(entry.buffer, close_reason, notification)
      put_subscription(state, id, %{entry | buffer: buffer})
    end
  end

  defp closed_before_acknowledgement({:error, error}), do: error

  defp closed_before_acknowledgement(:complete) do
    Transport.connection_error("The server ended the subscription before acknowledging it", nil)
  end

  # A cancellation from this side: the owner closed the subscription or went
  # away. A stream the server has already ended needs no cancellation.
  defp cancel_subscription(state, id) do
    entry = Map.fetch!(state.subscriptions, id)

    _written =
      unless Buffer.terminal?(entry.buffer) do
        if entry.awaiting, do: :ok = cancel_timer(entry.awaiting)
        write(state.port, cancellation(id, @closed_by_client))
      end

    remove_subscription(state, id)
  end

  defp put_subscription(state, id, entry) do
    if Buffer.done?(entry.buffer),
      do: remove_subscription(state, id),
      else: put_in(state, [:subscriptions, id], entry)
  end

  defp remove_subscription(state, id) do
    {entry, subscriptions} = Map.pop!(state.subscriptions, id)
    Process.demonitor(entry.owner_monitor, [:flush])

    %{
      state
      | subscriptions: subscriptions,
        subscription_refs: Map.delete(state.subscription_refs, entry.ref),
        subscription_owners: Map.delete(state.subscription_owners, entry.owner_monitor)
    }
  end

  defp complete(state, id, response) do
    case pop_pending(state, id) do
      {nil, state} ->
        state

      {entry, state} ->
        deliver(entry, {:response, {:ok, response}})
        state
    end
  end

  defp progress(state, id, params) do
    entry = Map.fetch!(state.pending, id)
    deliver(entry, {:progress, params})
    deadline = Deadline.extend(entry.deadline)

    if deadline.at == entry.deadline.at do
      state
    else
      cancel_timer(entry)
      put_in(state, [:pending, id], start_timer(%{entry | deadline: deadline}, id))
    end
  end

  defp log(state, params) do
    case Enum.find(state.pending, fn {_id, entry} -> Map.get(entry, :log?, false) end) do
      {_id, entry} -> deliver(entry, {:log, params})
      nil -> :ok
    end

    state
  end

  defp pop_pending(state, id) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {nil, state}

      {entry, pending} ->
        cancel_timer(entry)
        Process.demonitor(entry.monitor, [:flush])

        {entry,
         %{
           state
           | pending: pending,
             tokens: Map.delete(state.tokens, entry.token),
             callers: Map.delete(state.callers, entry.monitor)
         }}
    end
  end

  defp deliver(%{reply_to: reply_to}, message), do: send(reply_to, {reply_to, message})

  defp submit(pid, call) do
    GenServer.call(pid, call, :infinity)
  catch
    :exit, reason ->
      {:error, Transport.connection_error("The stdio connection is closed", reason)}
  end

  defp await(pid, id, reply_to, monitor, {on_progress, on_log} = callbacks) do
    receive do
      {^reply_to, {:progress, params}} ->
        run_callback(pid, id, reply_to, on_progress, params)
        await(pid, id, reply_to, monitor, callbacks)

      {^reply_to, {:log, params}} ->
        run_callback(pid, id, reply_to, on_log, params)
        await(pid, id, reply_to, monitor, callbacks)

      {^reply_to, {:response, response}} ->
        response

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, Transport.connection_error("The stdio connection is closed", reason)}
    end
  end

  defp run_callback(pid, id, reply_to, callback, params) do
    callback.(params)
  catch
    kind, reason ->
      GenServer.cast(pid, {:abandon, id, reply_to})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp write(port, message) do
    true = Port.command(port, Framing.encode_message(message))
    :ok
  rescue
    ArgumentError ->
      {:error, Transport.connection_error("The stdio server is not accepting input", :closed)}
  end

  defp cancellation(id, reason) do
    %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => id, "reason" => reason}
    }
  end

  defp method_not_found(id, method), do: error_response(id, Error.method_not_found(method))

  defp start_timer(entry, id) do
    case Deadline.remaining(entry.deadline) do
      :infinity ->
        Map.put(entry, :timer, nil)

      remaining ->
        tag = make_ref()
        timer = Process.send_after(self(), {:request_timeout, id, tag}, remaining)
        Map.put(entry, :timer, {timer, tag})
    end
  end

  defp cancel_timer(%{timer: nil}), do: :ok

  defp cancel_timer(%{timer: {timer, _tag}}) do
    _remaining = Process.cancel_timer(timer)
    :ok
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  defp find_executable(command) do
    path =
      if Path.type(command) == :absolute,
        do: command,
        else: System.find_executable(command)

    if is_binary(path) and File.regular?(path) do
      {:ok, path}
    else
      {:error, Transport.connection_error("Executable not found: #{command}", :enoent)}
    end
  end

  defp port_options(args, opts) do
    base = [:binary, :exit_status, :use_stdio, :hide, {:line, @line_bytes}, {:args, args}]

    base
    |> maybe_add(:cd, Keyword.get(opts, :cd), &String.to_charlist/1)
    |> maybe_add(:env, Keyword.get(opts, :env), &port_env/1)
  end

  defp maybe_add(options, _key, nil, _convert), do: options
  defp maybe_add(options, key, value, convert), do: [{key, convert.(value)} | options]

  defp port_env(env) do
    Enum.map(env, fn
      {name, nil} -> {String.to_charlist(name), false}
      {name, value} -> {String.to_charlist(name), String.to_charlist(value)}
    end)
  end
end
