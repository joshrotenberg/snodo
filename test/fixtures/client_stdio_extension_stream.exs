defmodule ExtensionStreamFixture do
  @moduledoc false

  @subscription_id "io.modelcontextprotocol/subscriptionId"

  def run do
    Enum.reduce(IO.binstream(:stdio, :line), %{streams: %{}, cancelled: []}, fn line, state ->
      handle(JSON.decode!(line), state)
    end)
  end

  defp handle(%{"method" => "com.example/stream", "id" => id, "params" => params}, state) do
    case params["name"] do
      "refused" ->
        write(%{"id" => id, "error" => %{"code" => -32_024, "message" => "Forbidden"}})
        state

      "unrelated" ->
        frame(id + 1, "active", %{"name" => "unrelated"})
        state

      name ->
        frame(id, "active", %{"name" => name, "cursor" => nil})
        put_in(state.streams[name], id)
    end
  end

  defp handle(%{"method" => "notifications/cancelled", "params" => %{"requestId" => id}}, state) do
    streams = Map.reject(state.streams, fn {_name, stream_id} -> stream_id == id end)
    %{state | streams: streams, cancelled: state.cancelled ++ [id]}
  end

  defp handle(%{"method" => "ping", "id" => id, "params" => params}, state) do
    state =
      case params do
        %{"emit" => name} ->
          frame(Map.fetch!(state.streams, name), "event", %{"name" => name})
          state

        %{"terminate" => name} ->
          {stream_id, streams} = Map.pop!(state.streams, name)
          frame(stream_id, "terminated", %{"code" => -32_024})
          frame(stream_id, "event", %{"name" => "late"})
          %{state | streams: streams}

        _none ->
          state
      end

    write(%{"id" => id, "result" => %{"cancelled" => state.cancelled}})
    state
  end

  defp frame(id, type, params) do
    params = Map.put(params, "_meta", %{@subscription_id => id})
    write(%{"method" => "com.example/" <> type, "params" => params})
  end

  defp write(message) do
    IO.puts(JSON.encode!(Map.put(message, "jsonrpc", "2.0")))
  end
end

ExtensionStreamFixture.run()
