defmodule Snodo.Transport.PlugSessionTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Protocol.{V2025_06_18, V2025_11_25, V2026_07_28}
  alias Snodo.Server.Executor
  alias Snodo.Session.Manager
  alias Snodo.Subscription.Hub

  defmodule Ask do
    @moduledoc false
    use Snodo.Tool, name: "ask"

    @impl true
    def call(_arguments, context) do
      request =
        Snodo.Elicitation.form("Name?", %{
          "type" => "object",
          "properties" => %{"name" => %{"type" => "string"}},
          "required" => ["name"]
        })

      case Snodo.Elicitation.response(context, "name", request) do
        :missing ->
          {:ok, Snodo.Result.input_required(input_requests: %{"name" => request})}

        {:ok, %{"content" => %{"name" => name}}} ->
          {:ok, Snodo.Result.text("Hello, #{name}")}
      end
    end
  end

  defmodule Slow do
    @moduledoc false
    use Snodo.Tool, name: "slow"

    @impl true
    def call(_arguments, _context) do
      Process.sleep(300)
      {:ok, Snodo.Result.text("done")}
    end
  end

  # Gives every request the same principal and cancellation scope, as one
  # user's two clients would have.
  defmodule SameUser do
    @moduledoc false
    @behaviour Plug

    alias Plug.Conn
    alias Snodo.Transport.Plug, as: MCPPlug

    @impl true
    def init(opts), do: MCPPlug.init(opts)

    @impl true
    def call(conn, opts) do
      conn
      |> Conn.assign(:mcp_auth, %{principal: "alice"})
      |> Conn.assign(:mcp_cancellation_scope, "alice-client")
      |> MCPPlug.call(opts)
    end
  end

  setup tags do
    hub = start_supervised!(Hub)
    executor = :"plug_session_executor_#{System.unique_integer([:positive])}"
    manager = :"plug_session_manager_#{System.unique_integer([:positive])}"
    start_supervised!({Executor, name: executor})
    start_supervised!({Manager, name: manager, event_replay: Map.get(tags, :event_replay, false)})

    runtime =
      Snodo.Server.Runtime.new(
        router:
          Snodo.Router.new()
          |> Snodo.Router.register_tool(Ask)
          |> Snodo.Router.register_tool(Slow),
        protocols: [V2026_07_28, V2025_11_25, V2025_06_18],
        server_info: %{"name" => "plug-sessions", "version" => "0.1.0"},
        capabilities: %{"tools" => %{"listChanged" => true}},
        subscription_source: Hub.source(hub)
      )

    listener =
      start_supervised!(
        {Bandit,
         plug:
           {Snodo.Transport.Plug,
            runtime: runtime, executor: executor, sessions: manager, subscription_keepalive_ms: 50},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

    %{
      hub: hub,
      port: port,
      url: "http://127.0.0.1:#{port}/mcp",
      manager: manager,
      runtime: runtime,
      executor: executor
    }
  end

  test "Snodo.Client answers an elicitation over the Plug", %{url: url} do
    form = fn _params -> {:ok, %{"action" => "accept", "content" => %{"name" => "Ada"}}} end

    {:ok, client} =
      Client.connect({:http, url}, protocol: "2025-11-25", input_handlers: %{form: form})

    assert {:ok, %{"content" => [%{"text" => "Hello, Ada"}]}} =
             Client.call_tool(client, "ask", %{})

    Client.close(client)
  end

  test "the standalone stream carries list changes, one per session, until DELETE", %{
    hub: hub,
    port: port,
    manager: manager
  } do
    {200, headers, _body} = request(port, "POST", initialize_headers(), initialize())
    id = header(headers, "mcp-session-id")
    assert Manager.count(manager) == 1

    stream = open_stream(port, id)
    assert {409, _headers, _body} = request(port, "GET", stream_headers(id), "")

    {:ok, _report} = Hub.notify_tools_list_changed(hub)
    assert recv_until(stream, "notifications/tools/list_changed", "") =~ "event: message"

    assert {200, _headers, _body} = request(port, "DELETE", session_headers(id), "")
    assert {404, _headers, _body} = request(port, "DELETE", session_headers(id), "")
    assert Manager.count(manager) == 0
    :gen_tcp.close(stream)
  end

  @tag event_replay: [max_events: 1]
  test "the Plug resumes a standalone GET stream and rejects an evicted cursor", %{
    hub: hub,
    port: port,
    manager: manager
  } do
    {200, response_headers, _body} = request(port, "POST", initialize_headers(), initialize())
    id = header(response_headers, "mcp-session-id")
    headers = stream_headers(id)

    {socket, buffer} = open_replay_stream(port, headers)
    {{initial, nil}, _buffer} = next_replay_event(socket, buffer)
    disconnect_replay_stream(socket, manager, id)
    {:ok, _report} = Hub.notify_tools_list_changed(hub)

    {socket, buffer} = open_replay_stream(port, headers ++ [{"last-event-id", initial}])

    {{first, %{"method" => "notifications/tools/list_changed"}}, buffer} =
      next_replay_event(socket, buffer)

    {:ok, _report} = Hub.notify_tools_list_changed(hub)

    {{second, %{"method" => "notifications/tools/list_changed"}}, _buffer} =
      next_replay_event(socket, buffer)

    assert second != first

    disconnect_replay_stream(socket, manager, id)

    assert {410, response_headers, _} =
             replay_refusal(port, headers ++ [{"last-event-id", initial}])

    assert header(response_headers, "cache-control") == "no-store"

    {200, other_headers, _body} = request(port, "POST", initialize_headers(), initialize())
    other_id = header(other_headers, "mcp-session-id")

    assert {410, _, _} =
             request(port, "GET", stream_headers(other_id) ++ [{"last-event-id", second}], "")
  end

  test "a cancellation on one session does not reach another session of the same user", %{
    runtime: runtime,
    executor: executor,
    manager: manager
  } do
    listener =
      start_supervised!(
        {Bandit,
         plug: {SameUser, runtime: runtime, executor: executor, sessions: manager},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: :same_user
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    {200, first_headers, _body} = request(port, "POST", initialize_headers(), initialize())
    {200, second_headers, _body} = request(port, "POST", initialize_headers(), initialize())
    first = header(first_headers, "mcp-session-id")
    second = header(second_headers, "mcp-session-id")

    call =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 7,
        "method" => "tools/call",
        "params" => %{"name" => "slow", "arguments" => %{}}
      })

    headers = fn id -> initialize_headers() ++ session_headers(id) end
    slow = Task.async(fn -> request(port, "POST", headers.(first), call) end)
    Process.sleep(50)

    # The same id on the second session is its own request, not a duplicate.
    assert {200, _headers, body} = request(port, "POST", headers.(second), call)
    assert body =~ "done"

    cancel =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "notifications/cancelled",
        "params" => %{"requestId" => 7}
      })

    assert {202, _headers, _body} = request(port, "POST", headers.(second), cancel)
    assert {200, _headers, body} = Task.await(slow)
    assert body =~ "done"
  end

  test "a request that needs no session works while the manager is down", %{
    port: port,
    url: url
  } do
    :ok = stop_supervised(Manager)

    {:ok, client} = Client.connect({:http, url}, protocol: "2026-07-28")
    assert {:ok, tools} = Client.list_tools(client)
    assert "slow" in Enum.map(tools, & &1["name"])
    Client.close(client)

    list =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}})

    assert {404, _headers, _body} =
             request(port, "POST", initialize_headers() ++ session_headers("gone"), list)

    assert {500, _headers, _body} = request(port, "POST", initialize_headers(), initialize())
  end

  defp initialize do
    JSON.encode!(%{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-11-25",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "plug-session-test", "version" => "1"}
      }
    })
  end

  defp initialize_headers,
    do: [{"content-type", "application/json"}, {"accept", "application/json, text/event-stream"}]

  defp session_headers(id),
    do: [{"mcp-protocol-version", "2025-11-25"}, {"mcp-session-id", id}]

  defp stream_headers(id), do: [{"accept", "text/event-stream"} | session_headers(id)]

  defp open_stream(port, id) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, encoded("GET", stream_headers(id), ""))
    assert recv_until(socket, "\r\n\r\n", "") =~ "HTTP/1.1 200"
    socket
  end

  defp next_replay_event(socket, buffer) do
    case Regex.run(~r/id: ([^\r]+)\r\n(?:event: message\r\n)?data: ?([^\r]*)\r\n\r\n/, buffer,
           return: :index
         ) do
      [{start, length}, {id_start, id_length}, {data_start, data_length}] ->
        id = binary_part(buffer, id_start, id_length)
        data = binary_part(buffer, data_start, data_length)
        rest = binary_part(buffer, start + length, byte_size(buffer) - start - length)
        {{id, if(data == "", do: nil, else: JSON.decode!(data))}, rest}

      nil ->
        case :gen_tcp.recv(socket, 0, 2_000) do
          {:ok, chunk} ->
            next_replay_event(socket, buffer <> chunk)

          {:error, reason} ->
            flunk("stream ended before the next replay event: #{inspect(reason)}")
        end
    end
  end

  defp open_replay_stream(port, headers, attempts \\ 50) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, encoded("GET", headers, ""))
    head = recv_until(socket, "\r\n\r\n", "")

    cond do
      head =~ "HTTP/1.1 200" ->
        {socket, head}

      head =~ "HTTP/1.1 409" and attempts > 0 ->
        :gen_tcp.close(socket)
        open_replay_stream(port, headers, attempts - 1)

      true ->
        flunk("the standalone replay stream could not be opened: #{inspect(head)}")
    end
  end

  defp replay_refusal(port, headers, attempts \\ 50) do
    case request(port, "GET", headers, "") do
      {409, _, _} when attempts > 0 -> replay_refusal(port, headers, attempts - 1)
      response -> response
    end
  end

  defp disconnect_replay_stream(socket, manager, id) do
    {:ok, session} = Manager.admit(manager, id, nil)
    %{stream: %{pid: stream}} = :sys.get_state(session.pid)
    monitor = Process.monitor(stream)
    :gen_tcp.close(socket)
    assert_receive {:DOWN, ^monitor, :process, ^stream, _reason}, 2_000
  end

  defp request(port, method, headers, body) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, encoded(method, headers, body))
    response = recv_all(socket, "")
    [head, body] = :binary.split(response, "\r\n\r\n")
    [status_line | lines] = String.split(head, "\r\n")
    [_version, status | _reason] = String.split(status_line, " ")

    headers =
      Enum.map(lines, fn line ->
        [name, value] = :binary.split(line, ":")
        {String.downcase(name), String.trim(value)}
      end)

    {String.to_integer(status), headers, body}
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {key, value} -> key == name && value end)

  defp encoded(method, headers, body) do
    headers = [
      {"host", "127.0.0.1"},
      {"content-length", Integer.to_string(byte_size(body))},
      {"connection", "close"} | headers
    ]

    lines = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)
    [method, " /mcp HTTP/1.1\r\n", lines, "\r\n", body]
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, chunk} -> recv_all(socket, acc <> chunk)
      {:error, :closed} -> acc
    end
  end

  defp recv_until(socket, pattern, acc) do
    if String.contains?(acc, pattern) do
      acc
    else
      case :gen_tcp.recv(socket, 0, 2_000) do
        {:ok, chunk} -> recv_until(socket, pattern, acc <> chunk)
        {:error, reason} -> flunk("socket closed before #{inspect(pattern)}: #{inspect(reason)}")
      end
    end
  end
end
