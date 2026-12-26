defmodule Snodo.ExtensionRequestStreamTest do
  use ExUnit.Case, async: true

  alias Snodo.Extension.Method
  alias Snodo.Result
  alias Snodo.Server.Executor
  alias Snodo.Subscription
  alias Snodo.Subscription.Event
  alias Snodo.Test, as: MCPTest
  alias Snodo.Transport.Stdio
  alias Snodo.Transport.StreamableHTTP
  alias SnodoTest.TestFixtures
  alias SnodoTest.TestInput

  @stream_id_key "io.modelcontextprotocol/subscriptionId"

  defmodule ExampleStream do
    @behaviour Snodo.Extension
    @behaviour Subscription.Source
    @behaviour Subscription.Framing

    @impl Snodo.Extension
    def id, do: "com.example/request-stream"

    @impl Snodo.Extension
    def methods do
      [
        Method.new!(
          protocol_version: "2026-07-28",
          name: id(),
          operation: :stream,
          client_capability: :optional
        )
      ]
    end

    @impl Snodo.Extension
    def negotiate(_client, server), do: {:ok, server}

    @impl Snodo.Extension
    def transport_policy(_envelope, policy), do: %{policy | stream_mode: :sse}

    @impl Snodo.Extension
    def validate_operation(:stream, _params, _context), do: :ok

    @impl Snodo.Extension
    def dispatch(:stream, _params, context) do
      source = {__MODULE__, context.extension_options[id()]}
      context = request_context(context)

      with {:ok, stream} <- Subscription.open_request(source, __MODULE__, context) do
        if context.request_params["mode"] == "abandon",
          do: {:error, Snodo.Error.internal("Abandoned source")},
          else: {:ok, Result.subscription(stream)}
      end
    end

    defp request_context(%{request_params: %{"mode" => "wrong-id"}} = context),
      do: %{context | request_id: "wrong-id"}

    defp request_context(context), do: context

    @impl Snodo.Extension
    def shape_result(_operation, result, _context), do: result.value

    @impl Snodo.Extension
    def shape_error(error, _context), do: Snodo.Error.to_json_rpc(error)

    @impl Subscription.Source
    def open(filter, context, owner: owner) do
      send(owner, {:request_stream_open, context.request_id, filter})

      if context.request_params["mode"] == "progress" do
        :ok = Snodo.Progress.report(context, 1)
      end

      {:ok, filter,
       %{
         id: context.request_id,
         owner: owner,
         mode: context.request_params["mode"],
         pulls: :atomics.new(1, [])
       }}
    end

    @impl Subscription.Source
    def next(handle, owner: owner) do
      case :atomics.add_get(handle.pulls, 1, 1) do
        1 ->
          {:ok, Event.extension(id(), %{"example" => true}, %{"number" => 1})}

        _next when handle.mode == "wait" ->
          send(owner, {:request_stream_waiting, handle.id})

          receive do
            :close_source -> :closed
          end

        _next ->
          :closed
      end
    end

    @impl Subscription.Source
    def close(handle, reason, owner: owner) do
      send(owner, {:request_stream_closed, handle.id, reason})
      :ok
    end

    @impl Subscription.Framing
    def acknowledgement(%{mode: "malformed"}, _context) do
      {"notifications/example/active", %{"cursor" => <<255>>}}
    end

    def acknowledgement(%{mode: mode} = handle, _context)
        when mode in ["blocked-ack", "delayed-handoff"] do
      block_formatter(handle)
      active_acknowledgement()
    end

    def acknowledgement(_handle, _context), do: active_acknowledgement()

    defp active_acknowledgement do
      {"notifications/example/active",
       %{
         "cursor" => "initial",
         "_meta" => %{
           "io.modelcontextprotocol/subscriptionId" => "ignored",
           "com.example/trace" => 1
         }
       }}
    end

    @impl Subscription.Framing
    def notification(_event, %{mode: "blocked-notification"} = handle, _context) do
      block_formatter(handle)
      :drop
    end

    def notification(%Event{payload: payload}, _handle, _context),
      do: {"notifications/example/value", payload}

    defp block_formatter(handle) do
      send(handle.owner, {:formatter_blocked, handle.id, self()})

      receive do
        :release_formatter -> :ok
      end
    end
  end

  test "extension streams stamp the parent request ID and retain lifecycle ownership" do
    assert {:stream, stream} =
             MCPTest.dispatch(runtime(),
               protocol: "2026-07-28",
               id: 51,
               method: ExampleStream.id(),
               transport_metadata: %{subscription_owner: self()}
             )

    assert_receive {:request_stream_open, 51, %{}}

    assert {:ok,
            %{
              "jsonrpc" => "2.0",
              "method" => "notifications/example/active",
              "params" => %{
                "cursor" => "initial",
                "_meta" => %{@stream_id_key => 51, "com.example/trace" => 1}
              }
            }} = Subscription.acknowledgement(stream)

    {worker, monitor} = Subscription.start_worker(stream, self())
    assert :ok = Subscription.continue(worker)
    assert_receive {:mcp_subscription, ^worker, {:ok, event}}

    assert {:ok,
            %{
              "method" => "notifications/example/value",
              "params" => %{"number" => 1, "_meta" => %{@stream_id_key => 51}}
            }} = Subscription.notification(stream, event)

    assert :ok = Subscription.continue(worker)
    assert_receive {:mcp_subscription, ^worker, :closed}

    assert {:ok,
            %{
              "id" => 51,
              "result" => %{"resultType" => "complete", "_meta" => %{@stream_id_key => 51}}
            }} = Subscription.completion(stream)

    assert :ok = Subscription.close(stream, :complete)
    assert :ok = Subscription.stop_worker(worker, monitor)
    assert_receive {:request_stream_closed, 51, :complete}
    assert :ok = Subscription.close(stream, :complete)
    refute_received {:request_stream_closed, 51, _}
  end

  test "a request without a stream owner is rejected before opening the source" do
    assert {:ok, %{"error" => %{"code" => -32_602}}} =
             MCPTest.dispatch(runtime(), protocol: "2026-07-28", method: ExampleStream.id())

    refute_received {:request_stream_open, _, _}
  end

  test "an invalid acknowledgement fails before the HTTP stream starts and closes the handle" do
    reply = http_request(runtime(), "bad-ack", %{"mode" => "malformed"})

    assert reply =~ "HTTP/1.1 200"
    assert String.downcase(reply) =~ "content-type: application/json"
    [_headers, body] = String.split(reply, "\r\n\r\n", parts: 2)
    assert %{"id" => "bad-ack", "error" => %{"code" => -32_603}} = JSON.decode!(body)
    assert_receive {:request_stream_closed, "bad-ack", {:error, %Snodo.Error{}}}, 2_000
  end

  test "the native listener sends extension acknowledgement, event and completion frames" do
    reply = http_request(runtime(), "http-stream", %{})

    assert reply =~ "HTTP/1.1 200"
    assert String.downcase(reply) =~ "content-type: text/event-stream"

    assert [ack, event, completion] =
             Regex.scan(~r/data: ([^\r\n]+)/, reply, capture: :all_but_first)
             |> Enum.map(fn [frame] -> JSON.decode!(frame) end)

    assert %{
             "method" => "notifications/example/active",
             "params" => %{"_meta" => %{@stream_id_key => "http-stream"}}
           } = ack

    assert %{
             "method" => "notifications/example/value",
             "params" => %{"number" => 1, "_meta" => %{@stream_id_key => "http-stream"}}
           } = event

    assert %{"id" => "http-stream", "result" => %{"resultType" => "complete"}} = completion
    assert_receive {:request_stream_closed, "http-stream", :complete}
  end

  test "early progress and a request stream share one native HTTP response" do
    reply = http_request(runtime(), "http-progress", %{"mode" => "progress"})

    assert length(:binary.matches(reply, "HTTP/1.1 200")) == 1, reply

    assert [progress, ack, event, completion] =
             Regex.scan(~r/data: ([^\r\n]+)/, reply, capture: :all_but_first)
             |> Enum.map(fn [frame] -> JSON.decode!(frame) end)

    assert %{"method" => "notifications/progress", "params" => %{"progress" => 1}} = progress
    assert %{"method" => "notifications/example/active"} = ack
    assert %{"method" => "notifications/example/value"} = event
    assert %{"id" => "http-progress", "result" => %{"resultType" => "complete"}} = completion
    assert_receive {:request_stream_closed, "http-progress", :complete}
  end

  test "a stream with a different request ID is rejected and closed" do
    assert {:ok, %{"id" => "parent", "error" => %{"code" => -32_603}}} =
             MCPTest.dispatch(runtime(),
               protocol: "2026-07-28",
               id: "parent",
               method: ExampleStream.id(),
               params: %{"mode" => "wrong-id"},
               transport_metadata: %{subscription_owner: self()}
             )

    assert_receive {:request_stream_closed, "wrong-id", {:error, %Snodo.Error{}}}
    refute_received {:request_stream_closed, "wrong-id", _}
  end

  for mode <- ["blocked-ack", "blocked-notification"] do
    test "stdio closes the source when cancelled during #{mode}" do
      runtime = runtime()
      {:ok, input} = TestInput.start_link()
      {:ok, output} = StringIO.open("")
      server = Task.async(fn -> Stdio.serve(runtime, input: input, output: output) end)

      stream_id = unquote(mode)
      rpc = TestFixtures.request(stream_id, ExampleStream.id(), %{"mode" => stream_id})
      TestInput.push(input, JSON.encode!(rpc) <> "\n")
      assert_receive {:formatter_blocked, ^stream_id, formatter}, 2_000
      monitor = Process.monitor(formatter)

      TestInput.push(input, JSON.encode!(cancel(stream_id)) <> "\n")

      assert_receive {:request_stream_closed, ^stream_id, {:cancelled, "cancelled by test"}},
                     2_000

      assert_receive {:DOWN, ^monitor, :process, ^formatter, _reason}, 2_000

      TestInput.push(
        input,
        JSON.encode!(TestFixtures.request("still-open", "server/discover", %{})) <> "\n"
      )

      TestInput.eof(input)
      assert :ok = Task.await(server, 2_000)
      refute_received {:request_stream_closed, ^stream_id, _reason}

      {_input, written} = StringIO.contents(output)
      frames = written |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      assert Enum.any?(frames, &match?(%{"id" => "still-open", "result" => _}, &1))
      refute Enum.any?(frames, &(&1["id"] == stream_id))
    end
  end

  test "stdio cancels a completed execution before it hands off the stream" do
    executor = start_supervised!(Executor)
    {:ok, input} = TestInput.start_link()
    {:ok, output} = StringIO.open("")

    {:ok, stdio} =
      Stdio.start_link(runtime: runtime(), input: input, output: output, executor: executor)

    id = "late-cancel"
    request = TestFixtures.request(id, ExampleStream.id(), %{"mode" => "delayed-handoff"})
    TestInput.push(input, JSON.encode!(request) <> "\n")
    assert_receive {:formatter_blocked, ^id, formatter}, 2_000

    :ok = :sys.suspend(stdio)
    :erlang.trace(executor, true, [:send])

    try do
      send(stdio, {:stdio_line, JSON.encode!(cancel(id))})
      send(formatter, :release_formatter)

      assert_receive {:trace, ^executor, :send,
                      {:mcp_execution, ^executor, _, _, {:completed, {:stream, _}}}, ^stdio},
                     2_000
    after
      :erlang.trace(executor, false, [:send])
      :ok = :sys.resume(stdio)
    end

    assert_receive {:request_stream_closed, ^id, {:cancelled, "cancelled by test"}}, 2_000
    monitor = Process.monitor(stdio)
    TestInput.eof(input)
    assert_receive {:DOWN, ^monitor, :process, ^stdio, :normal}, 2_000
    assert {"", ""} = StringIO.contents(output)
  end

  test "native HTTP closes an abandoned source while keeping the connection open" do
    socket = connect_http(runtime())
    abandoned = TestFixtures.request("abandoned", ExampleStream.id(), %{"mode" => "abandon"})
    :ok = send_http(socket, abandoned, "keep-alive")

    assert_receive {:request_stream_closed, "abandoned",
                    {:disconnected, {:owner_down, :shutdown}}},
                   2_000

    discover = TestFixtures.request("same-socket", "server/discover")
    :ok = send_http(socket, discover, "close")
    reply = read_response(socket, [])
    assert reply =~ "Connection: keep-alive"
    assert length(:binary.matches(reply, "HTTP/1.1 200")) == 2
    assert reply =~ ~s("id":"abandoned")
    assert reply =~ ~s("id":"same-socket")
  end

  test "stdio cancels extension streams by request ID and releases the source" do
    runtime = runtime()
    {:ok, input} = TestInput.start_link()
    {:ok, output} = StringIO.open("")
    server = Task.async(fn -> Stdio.serve(runtime, input: input, output: output) end)

    rpc = TestFixtures.request("stdio-stream", ExampleStream.id(), %{"mode" => "wait"})
    TestInput.push(input, JSON.encode!(rpc) <> "\n")
    assert_receive {:request_stream_waiting, "stdio-stream"}, 2_000

    TestInput.push(input, JSON.encode!(cancel("stdio-stream")) <> "\n")

    assert_receive {:request_stream_closed, "stdio-stream", {:cancelled, "cancelled by test"}},
                   2_000

    TestInput.eof(input)
    assert :ok = Task.await(server, 2_000)

    {_input, output} = StringIO.contents(output)

    assert [ack, event] = output |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    assert ack["method"] == "notifications/example/active"
    assert event["method"] == "notifications/example/value"
    assert get_in(ack, ["params", "_meta", @stream_id_key]) == "stdio-stream"
    assert get_in(event, ["params", "_meta", @stream_id_key]) == "stdio-stream"
  end

  defp cancel(id) do
    %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => id, "reason" => "cancelled by test"}
    }
  end

  defp runtime do
    TestFixtures.runtime(extensions: [{ExampleStream, owner: self()}])
  end

  defp http_request(runtime, id, params) do
    socket = connect_http(runtime)
    request = TestFixtures.request(id, ExampleStream.id(), params)

    request =
      if params["mode"] == "progress",
        do: put_in(request["params"]["_meta"]["progressToken"], "stream-progress"),
        else: request

    :ok = send_http(socket, request, "close")
    read_response(socket, [])
  end

  defp connect_http(runtime) do
    listener = start_supervised!({StreamableHTTP.Server, runtime: runtime, port: 0})
    url = URI.parse(StreamableHTTP.Server.url(listener))
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, url.port, [:binary, active: false], 1_000)
    socket
  end

  defp send_http(socket, request, connection) do
    body = JSON.encode!(request)

    :gen_tcp.send(socket, [
      "POST /mcp HTTP/1.1\r\n",
      "Host: 127.0.0.1\r\n",
      "Content-Type: application/json\r\n",
      "Accept: application/json, text/event-stream\r\n",
      "Mcp-Protocol-Version: 2026-07-28\r\n",
      "Mcp-Method: #{request["method"]}\r\n",
      "Content-Length: #{byte_size(body)}\r\n",
      "Connection: #{connection}\r\n\r\n",
      body
    ])
  end

  defp read_response(socket, chunks) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, chunk} -> read_response(socket, [chunk | chunks])
      {:error, :closed} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
      {:error, reason} -> flunk("Could not read the stream response: #{inspect(reason)}")
    end
  end
end
