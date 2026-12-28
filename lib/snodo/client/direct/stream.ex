defmodule Snodo.Client.Direct.Stream do
  @moduledoc false
  # One subscription stream of an in-process client. The process
  # dispatches the request, then serves the server-side subscription the way
  # a server transport does: it owns the source worker, shapes each event
  # through `Snodo.Subscription`, and closes the source when the stream ends.
  # The shaped messages are read back as a remote transport would read them,
  # so the owner sees the same methods and params over every transport.

  use GenServer

  alias Snodo.Client.Response
  alias Snodo.Client.Subscription.Buffer
  alias Snodo.Client.Transport
  alias Snodo.Error
  alias Snodo.Server
  alias Snodo.Subscription

  @cancelled_by_client {:cancelled, "Closed by the client"}
  @owner_shutdown_ms 1_000

  @doc false
  @spec open(Snodo.Server.Runtime.t(), map(), Snodo.Transport.Context.t(), keyword()) ::
          {:ok, map(), pid()} | {:error, Snodo.Error.t()}
  def open(runtime, message, transport, opts) do
    {:ok, pid} = GenServer.start(__MODULE__, {runtime, message, transport, opts})

    case GenServer.call(pid, :open, :infinity) do
      {:ok, accepted} -> {:ok, accepted, pid}
      {:error, error} -> {:error, error}
    end
  end

  @impl GenServer
  def init({runtime, message, transport, opts}) do
    owner = Keyword.fetch!(opts, :owner)
    ref = Keyword.fetch!(opts, :ref)
    decode = Keyword.get(opts, :decode)
    _previous = if decode, do: Process.flag(:trap_exit, true)

    _watcher =
      if Keyword.get(opts, :abortable_open, false) do
        stream = self()
        spawn(fn -> watch_owner(owner, stream) end)
      end

    {:ok,
     %{
       runtime: runtime,
       message: message,
       transport: transport,
       decode: decode,
       opening: nil,
       ref: ref,
       owner_monitor: Process.monitor(owner),
       buffer: Buffer.new(owner, ref, opts),
       subscription: nil,
       worker: nil,
       monitor: nil
     }}
  end

  @impl GenServer
  def handle_call(:open, from, %{subscription: nil} = state) do
    transport = %{
      state.transport
      | metadata: Map.put(state.transport.metadata, :subscription_owner, self())
    }

    case Server.dispatch(state.runtime, state.message, transport) do
      {:stream, %Subscription{} = subscription} ->
        start_stream(%{state | subscription: subscription}, from)

      {:ok, response} when is_map(response) ->
        {:stop, :normal, {:error, before_acknowledgement(response)}, state}

      {:ok, nil} ->
        {:stop, :normal, {:error, Transport.connection_error("The server sent no response", nil)},
         state}
    end
  end

  def handle_call({:mcp_client_close, ref}, _from, %{ref: ref} = state) do
    {:stop, :normal, :ok, stop_stream(state, @cancelled_by_client)}
  end

  def handle_call({:mcp_client_close, _other}, _from, state), do: {:reply, :ok, state}

  @impl GenServer
  def handle_info({:mcp_client_demand, ref, n}, %{ref: ref} = state) do
    state = %{state | buffer: Buffer.demand(state.buffer, n)}
    if Buffer.done?(state.buffer), do: {:stop, :normal, state}, else: {:noreply, state}
  end

  def handle_info(
        {ref, frame},
        %{opening: %{task: %Task{ref: ref}, from: from, raw: raw}} = state
      ) do
    Process.demonitor(ref, [:flush])
    reply_open(grant_stream(%{state | opening: nil}, frame, raw), from)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{opening: %{task: %Task{ref: ref}, from: from}} = state
      ) do
    error = Transport.connection_error("The direct stream decoder exited", reason)
    state = %{state | opening: nil}
    reply_open(refuse_stream(state, error, {:error, error}), from)
  end

  def handle_info(
        {:mcp_subscription, worker, {:ok, frame}},
        %{worker: worker, decode: decode} = state
      )
      when is_function(decode, 3),
      do: handle_frame(state, frame)

  def handle_info({:mcp_subscription, worker, outcome}, %{worker: worker} = state) do
    handle_outcome(state, outcome)
  end

  def handle_info({:DOWN, monitor, :process, _worker, reason}, %{monitor: monitor} = state) do
    close_reason = Response.terminal(Subscription.failure(state.subscription, reason))
    finish(stop_stream(%{state | worker: nil, monitor: nil}, {:error, reason}), close_reason)
  end

  def handle_info({:DOWN, monitor, :process, _owner, reason}, %{owner_monitor: monitor} = state) do
    {:stop, :normal, stop_stream(state, {:disconnected, {:owner_down, reason}})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Give the stream's owner monitor time to close the source normally.
  # A blocked dispatch cannot handle that monitor, so stop the
  # process and let the subscription guard release any acquired source.
  defp watch_owner(owner, stream) do
    owner_monitor = Process.monitor(owner)
    stream_monitor = Process.monitor(stream)

    receive do
      {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
        receive do
          {:DOWN, ^stream_monitor, :process, ^stream, _reason} -> :ok
        after
          @owner_shutdown_ms -> Process.exit(stream, :kill)
        end

      {:DOWN, ^stream_monitor, :process, ^stream, _reason} ->
        :ok
    end
  end

  defp start_stream(state, from) do
    case Subscription.acknowledgement(state.subscription) do
      {:ok, frame} -> open_frame(state, from, frame)
      {:error, error} -> refuse_stream(state, error, {:error, error})
    end
  end

  defp open_frame(%{decode: nil} = state, _from, raw),
    do: grant_stream(state, decode_listen_frame(:opening, raw), raw)

  defp open_frame(state, from, raw) do
    decode = state.decode
    id = state.message["id"]
    task = Task.async(fn -> decode_frame(decode, :opening, id, raw) end)
    {:noreply, %{state | opening: %{task: task, from: from, raw: raw}}}
  end

  defp grant_stream(state, {:acknowledge, accepted}, _raw) when is_map(accepted) do
    {worker, monitor} = start_worker(state)
    :ok = Subscription.continue(worker)

    next =
      %{state | worker: worker, monitor: monitor}
      |> Map.drop([:runtime, :message, :transport])

    {:reply, {:ok, accepted}, next}
  end

  defp grant_stream(state, {:error, %Error{} = error}, _raw),
    do: refuse_stream(state, error, {:error, error})

  defp grant_stream(state, {:terminate, _method, _params, %Error{} = error}, _raw),
    do: refuse_stream(state, error, {:error, error})

  defp grant_stream(state, _invalid, raw) do
    error =
      Transport.connection_error("The server sent an invalid subscription acknowledgement", raw)

    refuse_stream(state, error, {:error, :invalid_acknowledgement})
  end

  defp start_worker(%{decode: nil, subscription: subscription}),
    do: Subscription.start_worker(subscription, self())

  defp start_worker(%{decode: decode, message: %{"id" => id}, subscription: subscription}) do
    Subscription.start_notification_worker(subscription, self(), fn frame ->
      decode_frame(decode, :open, id, frame)
    end)
  end

  defp refuse_stream(state, error, reason) do
    :ok = Subscription.close(state.subscription, reason)
    {:stop, :normal, {:error, error}, state}
  end

  defp reply_open({:reply, reply, state}, from) do
    GenServer.reply(from, reply)
    {:noreply, state}
  end

  defp reply_open({:stop, reason, reply, state}, from) do
    GenServer.reply(from, reply)
    {:stop, reason, state}
  end

  defp handle_outcome(state, {:ok, event}) do
    case Subscription.notification(state.subscription, event) do
      {:ok, notification} ->
        handle_frame(state, decode_listen_frame(:open, notification))

      :drop ->
        continue_stream(state)

      {:error, error} ->
        handle_outcome(state, {:error, error})
    end
  end

  defp handle_outcome(state, :drop), do: continue_stream(state)

  defp handle_outcome(state, :closed) do
    close_reason =
      case Subscription.completion(state.subscription) do
        {:ok, completion} -> Response.terminal(completion)
        {:error, error} -> Response.terminal(Subscription.failure(state.subscription, error))
      end

    finish(stop_stream(state, :complete), close_reason)
  end

  defp handle_outcome(state, {:error, reason}) do
    close_reason = Response.terminal(Subscription.failure(state.subscription, reason))
    finish(stop_stream(state, {:error, reason}), close_reason)
  end

  defp decode_frame(decode, phase, id, notification) do
    decode.(phase, id, notification)
  catch
    kind, reason ->
      {:error, Transport.connection_error("The direct stream decoder failed", {kind, reason})}
  end

  defp decode_listen_frame(:opening, %{"params" => %{"notifications" => accepted}})
       when is_map(accepted),
       do: {:acknowledge, accepted}

  defp decode_listen_frame(:open, %{"method" => method, "params" => params}),
    do: {:notification, method, params}

  defp decode_listen_frame(_phase, _message), do: :ignore

  defp handle_frame(state, {:notification, method, params} = frame)
       when is_nil(state.decode) or (is_binary(method) and is_map(params)),
       do: continue_stream(%{state | buffer: Buffer.push(state.buffer, frame)})

  defp handle_frame(state, :ignore), do: continue_stream(state)

  defp handle_frame(state, {:terminate, method, params, %Error{} = error})
       when is_binary(method) and is_map(params) do
    finish(stop_stream(state, :complete), {:error, error}, {:notification, method, params})
  end

  defp handle_frame(state, {:error, %Error{} = error}),
    do: finish(stop_stream(state, {:error, error}), {:error, error})

  defp handle_frame(state, invalid) do
    error =
      Transport.connection_error(
        "The extension decoder returned an invalid stream frame",
        invalid
      )

    handle_frame(state, {:error, error})
  end

  defp continue_stream(state) do
    :ok = Subscription.continue(state.worker)
    {:noreply, state}
  end

  # The source is closed and the worker stopped; the process stays until the
  # owner has taken the queued events and the terminal message.
  defp finish(state, close_reason, notification \\ nil) do
    state = %{state | buffer: Buffer.close(state.buffer, close_reason, notification)}
    if Buffer.done?(state.buffer), do: {:stop, :normal, state}, else: {:noreply, state}
  end

  defp stop_stream(%{subscription: nil} = state, _reason), do: state

  defp stop_stream(state, reason) do
    if Buffer.terminal?(state.buffer) do
      state
    else
      _decoder = if state.opening, do: Task.shutdown(state.opening.task, :brutal_kill)
      :ok = Subscription.close(state.subscription, reason)
      if state.worker, do: :ok = Subscription.stop_worker(state.worker, state.monitor)
      %{state | opening: nil, worker: nil, monitor: nil, subscription: nil, decode: nil}
    end
  end

  defp before_acknowledgement(response) do
    case Response.terminal(response) do
      {:error, error} ->
        error

      :complete ->
        Transport.connection_error(
          "The server ended the subscription before acknowledging it",
          response
        )
    end
  end
end
