defmodule Snodo.Client.HTTP.Stream do
  @moduledoc false
  # One request stream of an HTTP client. The process owns the
  # subscription's buffer and control messages; a linked reader process holds
  # the connection and blocks in `recv`, feeding each decoded message here.
  # Closing the socket from this process ends the reader's read, which is how
  # `close/1` and the owner's exit cancel the stream on the server.

  use GenServer

  alias Snodo.Client.Deadline
  alias Snodo.Client.HTTP
  alias Snodo.Client.Response
  alias Snodo.Client.Subscription.Buffer
  alias Snodo.Client.Transport

  @acknowledgement "notifications/subscriptions/acknowledged"

  @doc false
  @spec decode_listen_frame(:opening | :open, String.t() | integer(), map()) ::
          Transport.stream_frame()
  def decode_listen_frame(:opening, _id, %{
        "method" => @acknowledgement,
        "params" => %{"notifications" => accepted}
      })
      when is_map(accepted),
      do: {:acknowledge, accepted}

  def decode_listen_frame(:opening, _id, %{"method" => @acknowledgement, "params" => _} = message) do
    {:error,
     Transport.connection_error(
       "The server sent an invalid subscription acknowledgement",
       message
     )}
  end

  def decode_listen_frame(_phase, _id, %{"method" => @acknowledgement}), do: :ignore

  def decode_listen_frame(_phase, _id, %{"method" => method, "params" => params} = message)
      when is_binary(method) and is_map(params) and not is_map_key(message, "id"),
      do: {:notification, method, params}

  def decode_listen_frame(_phase, _id, _message), do: :ignore

  # `{:challenge, status, challenge}` is a 401 or 403 for the transport's
  # token provider; the process has stopped and the caller may open again.
  @doc false
  @spec open(map(), [{String.t(), String.t()}], map(), keyword()) ::
          {:ok, map(), pid()}
          | {:error, Snodo.Error.t()}
          | {:challenge, 401 | 403, Snodo.Client.Challenge.t() | nil}
  def open(http, headers, message, opts) do
    {:ok, pid} = GenServer.start(__MODULE__, {http, headers, message, opts})

    case GenServer.call(pid, :open, :infinity) do
      {:ok, accepted} -> {:ok, accepted, pid}
      {:error, error} -> {:error, error}
      {:challenge, _status, _challenge} = challenge -> challenge
    end
  end

  @impl GenServer
  def init({http, headers, message, opts}) do
    _previous = Process.flag(:trap_exit, true)
    owner = Keyword.fetch!(opts, :owner)
    ref = Keyword.fetch!(opts, :ref)

    {:ok,
     %{
       http: http,
       headers: headers,
       message: message,
       opts: opts,
       ref: ref,
       owner_monitor: Process.monitor(owner),
       buffer: Buffer.new(owner, ref, opts),
       caller: nil,
       reader: nil,
       socket: nil,
       opening_timer: nil
     }}
  end

  @impl GenServer
  def handle_call(:open, from, %{reader: nil} = state) do
    stream = self()
    %{http: http, headers: headers, message: message, opts: opts} = state
    reader = spawn_link(fn -> HTTP.read_stream(stream, http, headers, message, opts) end)
    {:noreply, %{state | caller: from, reader: reader}}
  end

  def handle_call({:mcp_client_close, ref}, _from, %{ref: ref} = state) do
    {:stop, :normal, :ok, disconnect(state)}
  end

  def handle_call({:mcp_client_close, _other}, _from, state), do: {:reply, :ok, state}

  @impl GenServer
  def handle_info({:mcp_stream_socket, socket, deadline}, state) do
    # The reader calls the extension decoder. The owner process can still
    # time out the open and close its socket if decoding has not returned.
    timer =
      case Deadline.remaining(deadline) do
        :infinity -> nil
        remaining -> Process.send_after(self(), {:mcp_stream_deadline, deadline}, remaining)
      end

    {:noreply, %{state | socket: socket, opening_timer: timer}}
  end

  def handle_info({:mcp_stream_deadline, deadline}, state) when not is_nil(state.caller) do
    handle_frame(state, {:error, Deadline.error(deadline)})
  end

  def handle_info({:mcp_stream_frame, frame}, state), do: handle_frame(state, frame)

  # A challenge is read from the response head, before any event, so the
  # opener is still waiting for it.
  def handle_info({:mcp_stream_end, {:challenge, _status, _challenge} = challenge}, state)
      when state.caller != nil do
    {:stop, :normal, reply(%{state | reader: nil, socket: nil}, challenge)}
  end

  def handle_info({:mcp_stream_end, outcome}, state) do
    state = %{state | reader: nil, socket: nil}

    cond do
      state.caller != nil ->
        {:stop, :normal, reply(state, {:error, ended_before_acknowledgement(outcome)})}

      Buffer.terminal?(state.buffer) ->
        {:noreply, state}

      true ->
        finish(state, stream_end_reason(outcome))
    end
  end

  def handle_info({:mcp_client_demand, ref, n}, %{ref: ref} = state) do
    state = %{state | buffer: Buffer.demand(state.buffer, n)}
    if Buffer.done?(state.buffer), do: {:stop, :normal, state}, else: {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _owner, _reason}, %{owner_monitor: monitor} = state) do
    {:stop, :normal, disconnect(state)}
  end

  def handle_info({:EXIT, reader, reason}, %{reader: reader} = state) do
    error = Transport.connection_error("The HTTP stream reader exited", reason)
    handle_info({:mcp_stream_end, {:error, error}}, state)
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    _state = disconnect(state)
    :ok
  end

  defp handle_frame(state, {:acknowledge, accepted})
       when is_map(accepted) and not is_nil(state.caller),
       do: {:noreply, reply(state, {:ok, accepted})}

  defp handle_frame(state, {:notification, method, params} = frame)
       when is_binary(method) and is_map(params),
       do: {:noreply, %{state | buffer: Buffer.push(state.buffer, frame)}}

  defp handle_frame(state, {:terminate, method, params, %Snodo.Error{} = error})
       when is_binary(method) and is_map(params) and is_nil(state.caller) do
    finish(disconnect(state), {:error, error}, {:notification, method, params})
  end

  defp handle_frame(state, {:terminate, _method, _params, %Snodo.Error{} = error}),
    do: handle_frame(state, {:error, error})

  defp handle_frame(state, {:error, %Snodo.Error{} = error}) when not is_nil(state.caller),
    do: {:stop, :normal, disconnect(reply(state, {:error, error}))}

  defp handle_frame(state, {:error, %Snodo.Error{} = error}),
    do: finish(disconnect(state), {:error, error})

  defp handle_frame(state, {:response, response}) do
    if state.caller do
      {:stop, :normal, disconnect(reply(state, {:error, before_acknowledgement(response)}))}
    else
      finish(disconnect(state), Response.terminal(response))
    end
  end

  defp handle_frame(state, other) do
    error =
      Transport.connection_error("The extension decoder returned an invalid stream frame", other)

    handle_frame(state, {:error, error})
  end

  # The connection is gone; the process stays until the owner has taken the
  # queued events and the terminal message.
  defp finish(state, close_reason), do: finish(state, close_reason, nil)

  defp finish(state, close_reason, notification) do
    state = %{state | buffer: Buffer.close(state.buffer, close_reason, notification)}
    if Buffer.done?(state.buffer), do: {:stop, :normal, state}, else: {:noreply, state}
  end

  defp reply(%{caller: from, opening_timer: timer} = state, response) do
    _remaining = if timer, do: Process.cancel_timer(timer)
    GenServer.reply(from, response)
    %{state | caller: nil, opening_timer: nil}
  end

  defp disconnect(%{reader: reader, socket: socket} = state) do
    if reader do
      Process.unlink(reader)
      Process.exit(reader, :kill)
    end

    if socket, do: HTTP.close_socket(socket)
    %{state | reader: nil, socket: nil}
  end

  defp stream_end_reason({:response, response}), do: Response.terminal(response)
  defp stream_end_reason({:error, error}), do: {:error, error}

  defp stream_end_reason(:ended),
    do: {:error, Transport.connection_error("The HTTP connection closed", :closed)}

  defp ended_before_acknowledgement({:response, response}), do: before_acknowledgement(response)
  defp ended_before_acknowledgement({:error, error}), do: error
  defp ended_before_acknowledgement(:ended), do: ended_early(:ended)

  defp before_acknowledgement(response) do
    case Response.terminal(response) do
      {:error, error} -> error
      :complete -> ended_early(response)
    end
  end

  defp ended_early(cause) do
    Transport.connection_error("The server ended the subscription before acknowledging it", cause)
  end
end
