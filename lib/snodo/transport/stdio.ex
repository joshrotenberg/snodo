defmodule Snodo.Transport.Stdio do
  @moduledoc """
  Concurrent newline-delimited JSON-RPC transport.

  A small coordinator owns framing and serializes complete stdout writes. Work
  is admitted through the optional, transport-neutral `Snodo.Server.Executor`, so
  the coordinator never awaits a handler and execution policy is reusable by
  other transports. `:request_timeout` includes queue wait and execution and
  defaults to 30,000 ms, including with an injected executor.
  `:max_queue_wait` sets an optional shorter queue cap for an owned executor,
  defaulting to `:infinity`. Configure an injected executor directly.

  `:write_timeout` is a positive millisecond limit, defaulting to 5,000. A single
  linked, monitored helper performs each write while the coordinator waits
  boundedly; there is no writer queue. Cancellation and EOF handling can wait
  up to this limit during a blocked write. A timeout or output error is terminal:
  the transport cancels its work and closes subscriptions, without attempting
  further writes. A timed-out device may already have accepted some bytes, so
  the transport never retries. Supplied I/O devices are never stopped or killed.

  `:redirect_logger?` defaults to `true`. With `:output` set to `:stdio`,
  the transport redirects the default `:logger_std_h` from stdout to stderr.
  The last transport using the redirect restores the original handler config
  if the installed config is still current. If the application changed or
  removed the handler in the meantime, it is left as is. Set
  `:redirect_logger?` to `false` to skip this change.

  `:max_line_bytes` limits one input message, counting its newline, and defaults
  to 2,000,000 bytes to match the HTTP listener's `:max_body_bytes`. A longer
  line is answered with -32600 and a null id without being decoded, the rest of
  it is discarded, and the next line is served normally.

  How much of a long line is held in memory depends on the input. The default
  `:stdio` input is read in chunks that hold at most `:max_line_bytes` of a line
  when the VM was started with `-noinput`, and on OTP 28 and later when standard
  input is a stream socket, which is what Node.js clients provide. Any other
  input is read a line at a time, and the device holds each line in full before
  returning it; the VM holds a line from standard input as a character list,
  many times its size. That covers a pipe on standard input, which Python and
  Erlang clients provide, unless the VM was started with `-noinput`, for example
  in a release's `vm.args`. With `-noinput`, nothing else in the VM can read
  standard input.

  An initialize-era client (2025-11-25 or 2025-06-18, when the runtime enables
  those dialects) negotiates its version once with `initialize`. The transport
  records the version from a successful result and gives every later message
  on the connection an `mcp-protocol-version` request header, the header HTTP
  requests carry, so dialect selection and validation are shared with HTTP. A
  2026-07-28 client does not send `initialize`, and its messages carry no such
  header.

  ## Initialize-era sessions

  With `sessions: true`, the connection is the `Snodo.Session` of an
  initialize-era client; no session ID is issued. After `initialize`, a
  handler's input requests are written to the client as server-to-client
  requests, the client's responses are routed back to them, and
  `resources/subscribe` and the list changes the runtime's
  `:subscription_source` publishes are written on the connection. Sessions
  are off by default, and the dialects then run sessionless. 2026-07-28
  clients are unaffected either way.

  ## Application notifications

  An application process can send a server-to-client notification on an open
  connection with `notify/3`, for example a vendor or experimental hint while
  the connection is idle. The handle is the transport's pid or registered
  name: the pid returned by `start_link/1`, or the `:name` passed to `serve/2`
  or `start_link/1`.

  Only methods listed in the `:notification_methods` option may be sent. The
  option is a list of method names, each starting with `notifications/`, and
  defaults to `[]`, so nothing is sendable unless the application enables it.
  The names of notifications the protocol defines, such as
  `notifications/progress` and `notifications/cancelled`, are refused at
  startup. The frame is `{"jsonrpc", "method", "params"}` with no id, written
  through the same serialized, deadline-bound path as responses, so frames never
  interleave.

  `notify/3` is synchronous and unbuffered: the caller waits for its own write,
  so at most one write is in flight and pending callers wait in the transport's
  mailbox, each bounded by its call timeout. It returns `{:error, :closed}` if
  the connection is gone, or `{:error, {:transport_down, reason}}` if the
  transport stopped abnormally while the call was waiting. A failed or
  timed-out write is terminal for the connection exactly as for a response,
  and the caller gets `{:error, {:output_failed, reason}}`. If the caller's
  own call timeout expires first it gets `{:error, :timeout}`, but the request
  stays in the transport's mailbox and the frame may still be written
  afterward; treat `:timeout` as "unknown". Invalid input returns
  `{:error, %Snodo.Error{}}` and writes nothing. Delivery is a hint: nothing is
  retried or queued across a failure.
  """

  @behaviour Snodo.Transport
  use GenServer

  alias Snodo.Envelope
  alias Snodo.Error
  alias Snodo.Progress
  alias Snodo.Server
  alias Snodo.Server.Executor
  alias Snodo.Server.Runtime
  alias Snodo.Session
  alias Snodo.Session.Exchange
  alias Snodo.Subscription
  alias Snodo.Subscription.RequestOwner
  alias Snodo.Transport.Context, as: TransportContext
  alias Snodo.Transport.Stdio.Framing
  alias Snodo.Transport.Stdio.LoggerRedirect
  alias Snodo.Transport.Stdio.Reader

  @default_request_timeout 30_000

  @type state :: %{
          runtime: Runtime.t(),
          input: IO.device(),
          output: IO.device(),
          writer: {IO.device(), pos_integer()},
          executor: pid(),
          executor_monitor: reference() | nil,
          serve_owner_monitor: reference() | nil,
          owns_executor?: boolean(),
          request_timeout: Executor.execution_timeout(),
          reader: pid() | nil,
          logger_redirect: pid() | nil,
          connection_ref: reference(),
          executions_by_id: map(),
          executions_by_ref: map(),
          subscriptions_by_id: map(),
          subscriptions_by_worker: map(),
          max_subscriptions: pos_integer(),
          max_line_bytes: pos_integer(),
          notification_methods: [String.t()],
          negotiated_version: String.t() | nil,
          log_level: Snodo.Logging.level() | nil,
          session: pid() | nil,
          eof?: boolean()
        }

  @impl true
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "Runs the stdio transport until EOF and all admitted requests finish."
  @spec serve(Runtime.t(), keyword()) :: :ok | {:error, term()}
  def serve(%Runtime{} = runtime, opts \\ []) do
    opts =
      opts
      |> Keyword.put(:runtime, runtime)
      |> Keyword.put(:defer_reader?, true)
      |> Keyword.put(:serve_owner, self())

    case GenServer.start(__MODULE__, opts, Keyword.take(opts, [:name])) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        :ok = GenServer.call(pid, :start_reader)

        receive do
          {:DOWN, ^monitor, :process, ^pid, :normal} -> :ok
          {:DOWN, ^monitor, :process, ^pid, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Sends a server-to-client notification on an open connection.

  `server` is the transport's pid or registered name. `method` must be listed
  in the transport's `:notification_methods`; `params` is a JSON-encodable map.
  See the module documentation for the failure behavior.
  """
  @spec notify(GenServer.server(), String.t(), map(), timeout()) ::
          :ok
          | {:error,
             Error.t()
             | :closed
             | :timeout
             | {:output_failed, term()}
             | {:transport_down, term()}}
  def notify(server, method, params \\ %{}, timeout \\ 10_000) do
    GenServer.call(server, {:notify, method, params}, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, {:noproc, _call} -> {:error, :closed}
    :exit, {:normal, _call} -> {:error, :closed}
    :exit, {:shutdown, _call} -> {:error, :closed}
    :exit, {{:shutdown, _}, _call} -> {:error, :closed}
    :exit, {reason, _call} -> {:error, {:transport_down, reason}}
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      type: :worker
    }
  end

  @impl true
  def init(opts) do
    max_line_bytes = validate_max_line_bytes!(Keyword.get(opts, :max_line_bytes, 2_000_000))
    _previous_trap_exit = Process.flag(:trap_exit, true)
    runtime = Keyword.fetch!(opts, :runtime)
    input = Keyword.get(opts, :input, :stdio)
    output = Keyword.get(opts, :output, :stdio)
    write_timeout = validate_write_timeout!(Keyword.get(opts, :write_timeout, 5_000))
    connection_ref = Keyword.get_lazy(opts, :connection_ref, &make_ref/0)
    {:ok, executor, owns_executor?} = start_executor(opts)
    executor_monitor = Process.monitor(executor)
    serve_owner_monitor = monitor_optional_owner(Keyword.get(opts, :serve_owner))

    session = start_session(Keyword.get(opts, :sessions, false), runtime)
    max_subscriptions = validate_max_subscriptions!(Keyword.get(opts, :max_subscriptions, 32))

    notification_methods =
      validate_notification_methods!(Keyword.get(opts, :notification_methods, []))

    logger_redirect =
      if output == :stdio and Keyword.get(opts, :redirect_logger?, true) do
        LoggerRedirect.acquire()
      end

    reader =
      if Keyword.get(opts, :defer_reader?, false),
        do: nil,
        else: Reader.start_link(input, max_line_bytes)

    {:ok,
     %{
       runtime: runtime,
       input: input,
       output: output,
       writer: {output, write_timeout},
       executor: executor,
       executor_monitor: executor_monitor,
       serve_owner_monitor: serve_owner_monitor,
       owns_executor?: owns_executor?,
       request_timeout: request_timeout(opts),
       reader: reader,
       logger_redirect: logger_redirect,
       connection_ref: connection_ref,
       executions_by_id: %{},
       executions_by_ref: %{},
       subscriptions_by_id: %{},
       subscriptions_by_worker: %{},
       max_subscriptions: max_subscriptions,
       max_line_bytes: max_line_bytes,
       notification_methods: notification_methods,
       negotiated_version: nil,
       log_level: nil,
       session: session,
       eof?: false
     }}
  end

  defp start_session(false, _runtime), do: nil

  defp start_session(true, runtime) do
    {:ok, session} = Session.start_link(runtime: runtime, stream: self())
    session
  end

  defp start_session(_invalid, _runtime),
    do: raise(ArgumentError, ":sessions must be a boolean")

  @impl true
  def handle_call(:start_reader, _from, %{reader: nil} = state) do
    reader = Reader.start_link(state.input, state.max_line_bytes)
    {:reply, :ok, %{state | reader: reader}}
  end

  def handle_call(:start_reader, _from, state), do: {:reply, :ok, state}

  def handle_call({:notify, method, params}, _from, state) do
    with :ok <- validate_notification(state.notification_methods, method, params),
         {:ok, frame} <- notification_frame(method, params) do
      case write_progress(state.writer, frame) do
        :ok ->
          {:reply, :ok, state}

        {:error, reason} ->
          {:stop, {:output_failed, reason}, {:error, {:output_failed, reason}}, state}
      end
    else
      {:error, %Error{}} = error -> {:reply, error, state}
    end
  end

  # A server-to-client request made on behalf of a request in flight.
  def handle_call({:mcp_stream_message, sink_ref, message}, _from, state) do
    if Enum.any?(state.executions_by_ref, fn {_ref, entry} ->
         entry.progress.sink.reference == sink_ref
       end) do
      case write_progress(state.writer, message) do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:stop, {:output_failed, reason}, {:error, :closed}, state}
      end
    else
      {:reply, {:error, :closed}, state}
    end
  end

  def handle_call({:mcp_progress, sink_ref, report}, from, state) do
    case Enum.find(state.executions_by_ref, fn {_ref, entry} ->
           entry.progress.sink.reference == sink_ref
         end) do
      {reference, entry} ->
        handle_progress(state, reference, entry, from, report)

      nil ->
        :ok = Progress.reply(from, report, {:error, :closed})
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stdio_line, line}, state) when byte_size(line) > state.max_line_bytes do
    refuse_long_line(state)
  end

  def handle_info(:stdio_line_too_long, state), do: refuse_long_line(state)

  def handle_info({:stdio_line, line}, state) do
    case Framing.decode_line(line) do
      {:ok, message} ->
        handle_message(message, state)

      {:error, %Error{} = error} ->
        write_error(state.writer, error)
        {:noreply, state}
    end
  end

  def handle_info(:stdio_eof, state) do
    state
    |> close_all_subscriptions(:disconnected)
    |> Map.put(:eof?, true)
    |> maybe_stop()
  end

  def handle_info(
        {:mcp_execution, executor, reference, _key, outcome},
        %{executor: executor} = state
      ) do
    case Map.pop(state.executions_by_ref, reference) do
      {nil, _executions_by_ref} ->
        {:noreply, state}

      {entry, executions_by_ref} ->
        :ok = Progress.close(entry.progress.sink)

        state =
          state
          |> Map.put(:executions_by_ref, executions_by_ref)
          |> delete_execution_id(entry.id, reference)

        try do
          handle_execution_outcome(state, entry, outcome)
        after
          RequestOwner.stop(entry.subscription_owner)
        end
    end
  end

  def handle_info({:mcp_subscription, worker, outcome}, state) do
    case Map.fetch(state.subscriptions_by_worker, worker) do
      {:ok, id} -> handle_subscription_outcome(state, id, outcome)
      :error -> {:noreply, state}
    end
  end

  # A message on the session's standalone stream, which over stdio is the
  # connection itself.
  def handle_info({:mcp_session_message, session, ref, message}, %{session: session} = state) do
    case write_progress(state.writer, message) do
      :ok ->
        send(session, {:mcp_session_written, ref, :ok})
        {:noreply, state}

      {:error, reason} ->
        {:stop, {:output_failed, reason}, state}
    end
  end

  def handle_info({:EXIT, session, _reason}, %{session: session} = state)
      when not is_nil(session),
      do: {:noreply, %{state | session: nil}}

  def handle_info({:stdio_read_error, _reason}, state) do
    write_error(state.writer, Error.parse_error("Failed to read stdio input"))
    {:noreply, state}
  end

  def handle_info(
        {:DOWN, monitor, :process, executor, reason},
        %{executor: executor, executor_monitor: monitor} = state
      ) do
    state = fail_pending_executions(state, reason)
    {:stop, {:executor_down, reason}, state}
  end

  def handle_info({:DOWN, monitor, :process, worker, reason}, state)
      when is_map_key(state.subscriptions_by_worker, worker) do
    case Map.fetch(state.subscriptions_by_worker, worker) do
      {:ok, id} ->
        case Map.fetch(state.subscriptions_by_id, id) do
          {:ok, %{monitor: ^monitor, subscription: subscription}} ->
            write_response(state.writer, Subscription.failure(subscription, reason))

            state
            |> remove_subscription(id, {:error, reason}, false)
            |> maybe_stop()

          _stale ->
            {:noreply, state}
        end

      :error ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:DOWN, monitor, :process, _owner, reason},
        %{serve_owner_monitor: monitor} = state
      ) do
    {:stop, {:serve_owner_down, reason}, state}
  end

  def handle_info({:EXIT, executor, _reason}, %{executor: executor} = state) do
    {:noreply, state}
  end

  def handle_info({:EXIT, reader, :normal}, %{reader: reader} = state) do
    {:noreply, state}
  end

  def handle_info({:EXIT, reader, _reason}, %{reader: reader} = state) do
    write_error(state.writer, Error.parse_error("Stdio reader terminated unexpectedly"))

    state
    |> close_all_subscriptions(:disconnected)
    |> Map.put(:eof?, true)
    |> maybe_stop()
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.executions_by_ref, fn {_reference, entry} ->
      Progress.close(entry.progress.sink)
      RequestOwner.stop(entry.subscription_owner)
    end)

    Enum.each(state.executions_by_ref, fn {_reference, entry} ->
      cancel_execution(state.executor, entry.key, :transport_closed)
    end)

    demonitor_optional(state.executor_monitor)
    demonitor_optional(state.serve_owner_monitor)

    if is_pid(state.reader) and Process.alive?(state.reader),
      do: Process.exit(state.reader, :shutdown)

    if state.owns_executor?, do: stop_executor(state.executor)
    if state.session, do: Session.close(state.session)

    _state = close_all_subscriptions(state, :disconnected)

    :ok
  after
    LoggerRedirect.release(state.logger_redirect)
  end

  defp fail_pending_executions(state, reason) do
    Enum.each(state.executions_by_ref, fn {_reference, entry} ->
      :ok = Progress.close(entry.progress.sink)
      RequestOwner.stop(entry.subscription_owner)

      write_execution_outcome(
        state.writer,
        state.runtime,
        entry,
        {:failed, {:executor_down, reason}}
      )
    end)

    %{state | executions_by_id: %{}, executions_by_ref: %{}}
  end

  defp validate_notification(allowed, method, params) do
    cond do
      not is_binary(method) ->
        {:error, Error.invalid_params("Notification method must be a string")}

      method not in allowed ->
        {:error, Error.invalid_params("Notification method is not enabled: #{method}")}

      not is_map(params) ->
        {:error, Error.invalid_params("Notification params must be a map")}

      true ->
        :ok
    end
  end

  # Encoding is checked before the write so an unencodable value cannot reach
  # the output.
  defp notification_frame(method, params) do
    frame = %{"jsonrpc" => "2.0", "method" => method, "params" => params}
    _encoded = Framing.encode_message(frame)
    {:ok, frame}
  rescue
    _exception -> {:error, Error.invalid_params("Notification params are not JSON-encodable")}
  end

  defp refuse_long_line(%{max_line_bytes: limit} = state) do
    error = Error.invalid_request("Message exceeds the #{limit}-byte line limit")
    write_error(state.writer, error)
    {:noreply, state}
  end

  # A response object is not work: it must not occupy the client's id or
  # produce a reply. On a session it answers a server request.
  defp handle_message(message, state) do
    if Envelope.response?(message) do
      _delivered = if state.session, do: Session.deliver(state.session, message)
      {:noreply, state}
    else
      handle_request_or_notification(message, state)
    end
  end

  defp handle_request_or_notification(message, state) do
    id = request_id(message)

    transport = transport_context(state, message)

    case {id, Server.resolve_notification(state.runtime, message, transport)} do
      {nil, {:ok, {:cancel, request_id, reason}}} ->
        {:noreply, cancel_request(state, request_id, reason)}

      {request_id, _classification}
      when not is_nil(request_id) and
             (is_map_key(state.executions_by_id, request_id) or
                is_map_key(state.subscriptions_by_id, request_id)) ->
        write_rejection(
          state.writer,
          state.runtime,
          message,
          transport,
          Error.invalid_request("Duplicate in-flight request id")
        )

        {:noreply, state}

      {_id, _classification} ->
        {:noreply, start_request(state, message, id)}
    end
  end

  defp start_request(state, message, id) do
    key = execution_key(state.connection_ref, id)
    runtime = state.runtime
    output = state.output
    sink = Progress.sink(self())
    subscription_owner = if not is_nil(id), do: RequestOwner.start(self())

    metadata =
      put_session(
        %{
          progress_sink: sink,
          subscription_owner: subscription_owner,
          subscription_slot: subscription_slot(state),
          log_level: state.log_level
        },
        state,
        message
      )

    transport = transport_context(state, message, metadata)

    work = fn cancellation ->
      route_raw_io_to_stderr(output)
      transport = put_in(transport.metadata[:cancellation], cancellation)

      try do
        Exchange.dispatch(runtime, message, transport)
      after
        Progress.close(sink)
      end
    end

    case submit_execution(state.executor, key, work, state.request_timeout) do
      {:ok, reference} ->
        state
        |> Map.update!(:executions_by_ref, fn executions ->
          entry = %{
            id: id,
            key: key,
            message: message,
            transport: transport,
            progress: Progress.state(sink),
            subscription_owner: subscription_owner
          }

          Map.put(executions, reference, entry)
        end)
        |> maybe_put_execution_id(id, reference)

      {:error, :overloaded} ->
        RequestOwner.stop(subscription_owner)

        write_rejection(
          state.writer,
          runtime,
          message,
          transport,
          Error.internal("Server execution capacity exhausted")
        )

        state

      {:error, :duplicate_key} ->
        RequestOwner.stop(subscription_owner)

        write_rejection(
          state.writer,
          runtime,
          message,
          transport,
          Error.invalid_request("Duplicate in-flight request id")
        )

        state

      {:error, {:executor_unavailable, reason}} ->
        RequestOwner.stop(subscription_owner)

        write_rejection(
          state.writer,
          runtime,
          message,
          transport,
          Error.internal("Request executor unavailable", reason)
        )

        mark_executor_unavailable(state)
    end
  end

  # An initialize-era client's messages belong to the connection's session:
  # its initialize, and everything after a version was negotiated.
  defp put_session(metadata, %{session: nil}, _message), do: metadata

  defp put_session(metadata, %{session: session, negotiated_version: version}, message) do
    if version || match?(%{"method" => "initialize"}, message),
      do: Map.put(metadata, :session, Session.info(session)),
      else: metadata
  catch
    :exit, _session_gone -> metadata
  end

  defp cancel_request(state, request_id, reason) do
    case Map.fetch(state.subscriptions_by_id, request_id) do
      {:ok, _entry} ->
        remove_subscription(state, request_id, {:cancelled, reason})

      :error ->
        with {:ok, reference} <- Map.fetch(state.executions_by_id, request_id),
             {:ok, %{key: key} = entry} <- Map.fetch(state.executions_by_ref, reference),
             outcome when outcome in [:ok, {:error, :not_found}] <-
               cancel_execution(state.executor, key, reason) do
          # A completed execution's result may still be in our mailbox.
          # Close its pending owner before discarding that result.
          :ok = Progress.close(entry.progress.sink)
          RequestOwner.stop(entry.subscription_owner, {:cancelled, reason})

          state
          |> Map.update!(:executions_by_ref, &Map.delete(&1, reference))
          |> delete_execution_id(request_id, reference)
        else
          _missing_or_already_finished -> state
        end
    end
  end

  defp handle_progress(state, reference, entry, from, report) do
    case Progress.accept(entry.progress, from, report) do
      {:ok, notification, progress} ->
        case write_progress(state.writer, notification) do
          :ok ->
            :ok = Progress.reply(from, report, :ok)
            entry = %{entry | progress: progress}
            {:noreply, put_in(state.executions_by_ref[reference], entry)}

          {:error, reason} ->
            :ok = Progress.close(entry.progress.sink)
            :ok = Progress.reply(from, report, {:error, :closed})
            {:stop, {:output_failed, reason}, state}
        end

      {:error, reason} ->
        :ok = Progress.reply(from, report, {:error, reason})
        {:noreply, state}
    end
  end

  defp write_progress(output, notification) do
    write_response(output, notification)
  catch
    :exit, {:output_failed, reason} -> {:error, reason}
    kind, reason -> {:error, {kind, reason}}
  end

  defp request_id(message) when is_map(message) do
    case Map.fetch(message, "id") do
      {:ok, id} -> if Envelope.bounded_id?(id), do: id, else: nil
      :error -> nil
    end
  end

  defp request_id(_message), do: nil

  defp transport_context(state, message, metadata \\ %{}) do
    %TransportContext{
      transport: :stdio,
      connection_ref: state.connection_ref,
      request_headers: negotiated_headers(state.negotiated_version, message),
      metadata: metadata
    }
  end

  # A repeated `initialize` negotiates afresh, so it never carries the old
  # version.
  defp negotiated_headers(nil, _message), do: %{}
  defp negotiated_headers(_version, %{"method" => "initialize"}), do: %{}
  defp negotiated_headers(version, _message), do: %{"mcp-protocol-version" => version}

  defp maybe_put_execution_id(state, nil, _reference), do: state

  defp maybe_put_execution_id(state, id, reference) do
    Map.update!(state, :executions_by_id, &Map.put(&1, id, reference))
  end

  defp delete_execution_id(state, nil, _reference), do: state

  defp delete_execution_id(state, id, reference) do
    Map.update!(state, :executions_by_id, fn executions ->
      case executions do
        %{^id => ^reference} -> Map.delete(executions, id)
        _other -> executions
      end
    end)
  end

  defp maybe_stop(
         %{
           eof?: true,
           executions_by_ref: executions,
           subscriptions_by_id: subscriptions
         } = state
       )
       when map_size(executions) == 0 and map_size(subscriptions) == 0,
       do: {:stop, :normal, state}

  defp maybe_stop(state), do: {:noreply, state}

  defp maybe_write(_output, nil), do: :ok
  defp maybe_write(output, response), do: write_response(output, response)

  defp write_execution_outcome(_output, _runtime, _entry, {:cancelled, _reason}), do: :ok

  defp write_execution_outcome(output, _runtime, _entry, {:completed, {:ok, response}}) do
    maybe_write(output, response)
  end

  defp write_execution_outcome(output, runtime, entry, :queue_timed_out) do
    write_rejection(
      output,
      runtime,
      entry.message,
      entry.transport,
      Error.internal("Request expired in the execution queue")
    )
  end

  defp write_execution_outcome(output, runtime, entry, {:timed_out, _timeout}) do
    write_rejection(
      output,
      runtime,
      entry.message,
      entry.transport,
      Error.internal("Request execution timed out")
    )
  end

  defp write_execution_outcome(output, runtime, entry, {:failed, reason}) do
    write_rejection(
      output,
      runtime,
      entry.message,
      entry.transport,
      Error.internal("Request worker failed", reason)
    )
  end

  defp write_execution_outcome(output, runtime, entry, {:completed, invalid_result}) do
    write_rejection(
      output,
      runtime,
      entry.message,
      entry.transport,
      Error.internal("Request worker returned an invalid result", invalid_result)
    )
  end

  defp handle_execution_outcome(state, entry, {:completed, {:stream, subscription}}) do
    start_subscription(state, entry, subscription)
  end

  defp handle_execution_outcome(state, entry, outcome) do
    state = record_negotiated_version(state, entry.message, outcome)
    write_execution_outcome(state.writer, state.runtime, entry, outcome)
    maybe_stop(state)
  end

  defp record_negotiated_version(
         state,
         %{"method" => "initialize"},
         {:completed, {:ok, %{"result" => %{"protocolVersion" => version}}}}
       )
       when is_binary(version),
       do: %{state | negotiated_version: version, log_level: nil}

  # logging/setLevel holds for the rest of the connection.
  defp record_negotiated_version(
         state,
         %{"method" => "logging/setLevel", "params" => %{"level" => level}},
         {:completed, {:ok, %{"result" => _result}}}
       ),
       do: %{state | log_level: Snodo.Logging.parse_level(level)}

  defp record_negotiated_version(state, _message, _outcome), do: state

  defp start_subscription(%{eof?: true} = state, _entry, subscription) do
    :ok = Subscription.close(subscription, :disconnected)
    maybe_stop(state)
  end

  defp start_subscription(state, entry, subscription) do
    case acquire_subscription_slot(state, subscription) do
      {:ok, subscription} ->
        case Subscription.acknowledgement(subscription) do
          {:ok, acknowledgement} ->
            start_acknowledged_subscription(state, subscription, acknowledgement)

          {:error, error} ->
            :ok = Subscription.close(subscription, {:error, error})
            write_response(state.writer, Subscription.failure(subscription, error))
            maybe_stop(state)
        end

      {:error, reason} ->
        :ok = Subscription.close(subscription, {:error, reason})

        write_rejection(
          state.writer,
          state.runtime,
          entry.message,
          entry.transport,
          Error.internal("Server subscription capacity exhausted")
        )

        maybe_stop(state)
    end
  end

  defp subscription_slot(state),
    do: {state.executor, {__MODULE__, state.connection_ref}, state.max_subscriptions}

  defp acquire_subscription_slot(
         _state,
         %Subscription{slot_reservation: {executor, _reference}} = subscription
       )
       when is_pid(executor),
       do: {:ok, subscription}

  defp acquire_subscription_slot(state, subscription) do
    {executor, pool, limit} = subscription_slot(state)

    with {:ok, reservation} <- Executor.reserve_slot(executor, pool, limit, subscription.guard) do
      {:ok, %{subscription | slot_reservation: reservation}}
    end
  catch
    :exit, reason -> {:error, {:executor_unavailable, reason}}
  end

  defp start_acknowledged_subscription(state, subscription, acknowledgement) do
    # Transfer ownership before writing the acknowledgement, which can wait up
    # to `:write_timeout`.
    {worker, monitor} = Subscription.start_notification_worker(subscription, self())

    case write_progress(state.writer, acknowledgement) do
      :ok ->
        :ok = Subscription.continue(worker)
        id = subscription.id
        entry = %{subscription: subscription, worker: worker, monitor: monitor}

        state =
          state
          |> Map.update!(:subscriptions_by_id, &Map.put(&1, id, entry))
          |> Map.update!(:subscriptions_by_worker, &Map.put(&1, worker, id))

        {:noreply, state}

      {:error, reason} ->
        :ok = Subscription.close(subscription, {:error, {:output_failed, reason}})
        :ok = Subscription.stop_worker(worker, monitor)
        {:stop, {:output_failed, reason}, state}
    end
  end

  defp handle_subscription_outcome(state, id, {:ok, notification}) do
    %{worker: worker} = Map.fetch!(state.subscriptions_by_id, id)
    write_response(state.writer, notification)
    :ok = Subscription.continue(worker)
    {:noreply, state}
  end

  defp handle_subscription_outcome(state, id, :drop) do
    %{worker: worker} = Map.fetch!(state.subscriptions_by_id, id)
    :ok = Subscription.continue(worker)
    {:noreply, state}
  end

  defp handle_subscription_outcome(state, id, :closed) do
    %{subscription: subscription} = Map.fetch!(state.subscriptions_by_id, id)

    case Subscription.completion(subscription) do
      {:ok, completion} -> write_response(state.writer, completion)
      {:error, error} -> write_response(state.writer, Subscription.failure(subscription, error))
    end

    state
    |> remove_subscription(id, :complete)
    |> maybe_stop()
  end

  defp handle_subscription_outcome(state, id, {:error, reason}) do
    %{subscription: subscription} = Map.fetch!(state.subscriptions_by_id, id)
    write_response(state.writer, Subscription.failure(subscription, reason))

    state
    |> remove_subscription(id, {:error, reason})
    |> maybe_stop()
  end

  defp remove_subscription(state, id, reason, stop_worker? \\ true) do
    case Map.pop(state.subscriptions_by_id, id) do
      {nil, _subscriptions} ->
        state

      {%{subscription: subscription, worker: worker, monitor: monitor}, subscriptions} ->
        :ok = Subscription.close(subscription, reason)

        if stop_worker? do
          Subscription.stop_worker(worker, monitor)
        else
          Process.demonitor(monitor, [:flush])
        end

        %{
          state
          | subscriptions_by_id: subscriptions,
            subscriptions_by_worker: Map.delete(state.subscriptions_by_worker, worker)
        }
    end
  end

  defp close_all_subscriptions(state, reason) do
    Enum.reduce(Map.keys(state.subscriptions_by_id), state, fn id, next_state ->
      remove_subscription(next_state, id, reason)
    end)
  end

  defp write_rejection(output, runtime, message, transport, error) do
    {:ok, response} = Server.reject(runtime, message, transport, error)
    maybe_write(output, response)
  end

  defp write_error(output, error) do
    write_response(output, %{"jsonrpc" => "2.0", "id" => nil, "error" => Error.to_json_rpc(error)})
  end

  defp write_response({output, timeout}, response) do
    data = Framing.encode_message(response)
    owner = self()

    {writer, monitor} =
      Process.spawn(
        fn -> send(owner, {:stdio_write_result, self(), write_device(output, data)}) end,
        [:link, :monitor]
      )

    try do
      receive do
        {:stdio_write_result, ^writer, :ok} ->
          :ok

        {:stdio_write_result, ^writer, {:error, reason}} ->
          exit({:output_failed, reason})

        {:DOWN, ^monitor, :process, ^writer, reason} ->
          exit({:output_failed, {:writer_down, reason}})
      after
        timeout -> exit({:output_failed, :timeout})
      end
    after
      Process.exit(writer, :kill)
      Process.unlink(writer)
      Process.demonitor(monitor, [:flush])

      receive do
        {:EXIT, ^writer, _reason} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp write_device(output, data) do
    IO.binwrite(output, data)
  catch
    :error, reason -> {:error, reason}
    kind, reason -> {:error, {kind, reason}}
  end

  defp execution_key(connection_ref, nil), do: {:stdio, connection_ref, make_ref()}
  defp execution_key(connection_ref, id), do: {:stdio, connection_ref, id}

  defp submit_execution(executor, key, work, timeout) do
    Executor.submit(executor, key, work, timeout: timeout)
  catch
    :exit, reason -> {:error, {:executor_unavailable, reason}}
  end

  defp cancel_execution(executor, key, reason) do
    Executor.cancel(executor, key, reason)
  catch
    :exit, exit_reason -> {:error, {:executor_unavailable, exit_reason}}
  end

  defp monitor_optional_owner(owner) when is_pid(owner), do: Process.monitor(owner)
  defp monitor_optional_owner(nil), do: nil

  defp demonitor_optional(nil), do: :ok

  defp demonitor_optional(monitor) do
    Process.demonitor(monitor, [:flush])
    :ok
  end

  defp mark_executor_unavailable(%{executor_monitor: nil} = state), do: state

  defp mark_executor_unavailable(state) do
    demonitor_optional(state.executor_monitor)
    %{state | executor_monitor: nil}
  end

  defp stop_executor(executor) do
    if Process.alive?(executor), do: GenServer.stop(executor, :normal)
    :ok
  catch
    :exit, _reason -> :ok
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

  defp request_timeout(opts) do
    case Keyword.get(opts, :request_timeout, :default) do
      :default -> @default_request_timeout
      timeout -> timeout
    end
  end

  defp executor_options(opts) do
    options = Keyword.take(opts, [:max_concurrency, :max_queue, :max_queue_wait])

    case Keyword.get(opts, :request_timeout, :default) do
      :default -> options
      timeout -> Keyword.put(options, :default_timeout, timeout)
    end
  end

  defp validate_max_subscriptions!(value) when is_integer(value) and value > 0, do: value

  defp validate_max_subscriptions!(_invalid) do
    raise ArgumentError, ":max_subscriptions must be a positive integer"
  end

  defp validate_max_line_bytes!(value) when is_integer(value) and value > 0, do: value

  defp validate_max_line_bytes!(_invalid) do
    raise ArgumentError, ":max_line_bytes must be a positive integer"
  end

  @reserved_notifications [
    "notifications/cancelled",
    "notifications/progress",
    "notifications/message",
    "notifications/initialized",
    "notifications/tools/list_changed",
    "notifications/prompts/list_changed",
    "notifications/resources/list_changed",
    "notifications/resources/updated",
    "notifications/roots/list_changed",
    "notifications/elicitation/complete",
    "notifications/tasks/status",
    "notifications/subscriptions/acknowledged",
    "notifications/subscriptions/listen"
  ]

  defp validate_notification_methods!(methods) when is_list(methods) do
    valid? =
      Enum.all?(methods, fn method ->
        is_binary(method) and String.starts_with?(method, "notifications/") and
          method not in @reserved_notifications
      end)

    if valid?,
      do: methods,
      else:
        raise(
          ArgumentError,
          ":notification_methods must be strings starting with \"notifications/\" " <>
            "that the protocol does not define"
        )
  end

  defp validate_notification_methods!(_invalid) do
    raise ArgumentError, ":notification_methods must be a list of method names"
  end

  defp validate_write_timeout!(value) when is_integer(value) and value > 0, do: value

  defp validate_write_timeout!(_invalid) do
    raise ArgumentError, ":write_timeout must be a positive integer"
  end

  defp route_raw_io_to_stderr(:stdio) do
    case Process.whereis(:standard_error) do
      device when is_pid(device) -> Process.group_leader(self(), device)
      nil -> :ok
    end
  end

  defp route_raw_io_to_stderr(_custom_output), do: :ok
end
