defmodule Snodo.Extensions.EventsAcceptanceTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Extensions.Events
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Router
  alias Snodo.Server
  alias Snodo.Transport.Context, as: TransportContext
  alias Snodo.Transport.StreamableHTTP

  @arguments %{"type" => "object", "properties" => %{"region" => %{"type" => "string"}}}
  @payload %{"type" => "object", "properties" => %{"count" => %{"type" => "integer"}}}
  @occurrence %{
    "eventId" => "counter-1",
    "timestamp" => "2026-12-26T12:00:00Z",
    "data" => %{"count" => 1}
  }

  defmodule CounterTool do
    use Snodo.Tool, name: "counter", description: "Count in a tool region"

    input_schema(%{
      "type" => "object",
      "properties" => %{"region" => %{"type" => "string", "x-mcp-header" => "Tool-Region"}}
    })

    @impl true
    def call(_arguments, _context), do: {:ok, Snodo.Result.text("tool")}
  end

  defmodule DslCallbacks do
    def authorize(_arguments, _context), do: :ok
    def poll(_request, _context), do: {:ok, %{"events" => [], "cursor" => "head"}}
  end

  defmodule DslServer do
    use Snodo.Server,
      name: "events-dsl",
      version: "1",
      extensions: [
        Events.extension(
          events: [
            {%{
               "name" => "ready",
               "inputSchema" => %{"type" => "object"},
               "payloadSchema" => %{"type" => "object"}
             }, [authorize: &DslCallbacks.authorize/2, poll: &DslCallbacks.poll/2]}
          ]
        )
      ]
  end

  test "installs through the server DSL with remote captures and default visibility" do
    runtime = DslServer.runtime()

    assert %{"result" => %{"events" => [%{"name" => "ready", "description" => "ready"}]}} =
             dispatch(runtime, "events/list")

    assert %{"result" => %{"events" => [], "cursor" => "head"}} =
             dispatch(runtime, "events/poll", %{"name" => "ready"})
  end

  test "advertises Events to undeclared clients and paginates the visible catalog" do
    runtime =
      runtime(
        events: [
          definition("third"),
          definition("first"),
          definition("hidden", visible?: fn _context -> false end)
        ],
        page_size: 1
      )

    assert %{
             "result" => %{
               "capabilities" => %{"extensions" => %{"io.modelcontextprotocol/events" => %{}}}
             }
           } =
             dispatch(runtime, "server/discover")

    assert %{
             "result" => %{
               "resultType" => "complete",
               "events" => [first],
               "nextCursor" => cursor
             }
           } =
             dispatch(runtime, "events/list")

    assert first == %{
             "name" => "first",
             "description" => "first",
             "delivery" => ["poll"],
             "inputSchema" => @arguments,
             "payloadSchema" => @payload
           }

    assert %{"result" => final_page} = dispatch(runtime, "events/list", %{"cursor" => cursor})
    assert [%{"name" => "third"}] = final_page["events"]
    refute Map.has_key?(final_page, "nextCursor")

    assert %{"error" => %{"code" => -32_602}} =
             dispatch(runtime, "events/list", %{"cursor" => "bad"})
  end

  test "poll starts from now, passes replay limits to the source, and returns its cursor and flags" do
    receiver = self()
    recent = Map.put(@occurrence, "timestamp", DateTime.to_iso8601(DateTime.utc_now()))

    source = fn request, _context ->
      send(receiver, request)

      case request["cursor"] do
        nil ->
          {:ok, %{"events" => [], "cursor" => "before"}}

        "before" ->
          {:ok,
           %{
             "events" => [recent],
             "cursor" => "after",
             "hasMore" => true,
             "truncated" => true,
             "nextPollMs" => 500
           }}
      end
    end

    runtime = runtime(events: [definition("counter", poll: source)], max_events: 1)

    for initial <- [%{}, %{"cursor" => nil}] do
      assert %{
               "result" => %{
                 "resultType" => "complete",
                 "events" => [],
                 "cursor" => "before",
                 "nextPollMs" => 30_000
               }
             } =
               dispatch(
                 runtime,
                 "events/poll",
                 Map.merge(initial, %{"name" => "counter", "maxAgeMs" => 123})
               )

      assert_receive %{"cursor" => nil, "maxAgeMs" => nil}
    end

    replay = %{
      "name" => "counter",
      "arguments" => %{"region" => "west"},
      "cursor" => "before",
      "maxAgeMs" => 60_000,
      "maxEvents" => 10
    }

    expected = Map.put(recent, "name", "counter")

    assert %{
             "result" => %{
               "resultType" => "complete",
               "events" => [^expected],
               "cursor" => "after",
               "hasMore" => true,
               "truncated" => true,
               "nextPollMs" => 500
             }
           } = dispatch(runtime, "events/poll", replay)

    assert_receive %{"maxAgeMs" => 60_000, "maxEvents" => 1, "arguments" => %{"region" => "west"}}
  end

  test "truncates events below the replay age floor without losing cursor progress" do
    recent = %{
      @occurrence
      | "eventId" => "recent",
        "timestamp" => DateTime.to_iso8601(DateTime.utc_now())
    }

    old = %{@occurrence | "timestamp" => "2000-01-01T00:00:00Z"}
    source = fn _request, _context -> {:ok, %{"events" => [old, recent], "cursor" => "after"}} end
    runtime = runtime(events: [definition("counter", poll: source)])

    assert %{
             "result" => %{
               "events" => [%{"eventId" => "recent"}],
               "cursor" => "after",
               "truncated" => true
             }
           } =
             dispatch(runtime, "events/poll", %{
               "name" => "counter",
               "cursor" => "prior",
               "maxAgeMs" => 60_000
             })
  end

  test "live HTTP polls can deliver through source-owned leases without replay cursors" do
    leases = start_supervised!({Agent, fn -> %{} end})
    old_at = "2000-01-01T00:00:00Z"

    source = fn request, context ->
      %{
        "name" => name,
        "arguments" => %{"region" => region} = arguments,
        "cursor" => nil,
        "maxAgeMs" => nil,
        "maxEvents" => 1
      } = request

      key = {context.auth, name, arguments}

      count =
        Agent.get_and_update(leases, fn polls ->
          count = Map.get(polls, key, 0)
          {count, Map.put(polls, key, count + 1)}
        end)

      event = %{
        @occurrence
        | "eventId" => "#{context.auth.sub}:#{region}:#{count}",
          "timestamp" => old_at
      }

      {:ok, %{"events" => if(count in [1, 2], do: [event], else: []), "hasMore" => count == 1}}
    end

    runtime = runtime(events: [definition("counter", poll: {:live, source})], max_events: 1)

    requests =
      for {principal, region} <- [{"first", "west"}, {"second", "west"}, {"first", "east"}] do
        params = %{
          "name" => "counter",
          "arguments" => %{"region" => region},
          "maxEvents" => 10
        }

        assert %{status: 200, body: body} =
                 http_poll(runtime, [{"mcp-name", "counter"}], params, %{sub: principal})

        assert %{"result" => %{"events" => [], "cursor" => nil, "truncated" => false}} =
                 JSON.decode!(body)

        {principal, region, params}
      end

    for {principal, region, params} <- requests do
      first_page =
        if region == "east",
          do: Map.merge(params, %{"cursor" => "old", "maxAgeMs" => 1}),
          else: Map.put(params, "cursor", nil)

      for {page, request_params, more?} <- [
            {1, first_page, true},
            {2, params, false}
          ] do
        id = "#{principal}:#{region}:#{page}"

        assert %{status: 200, body: body} =
                 http_poll(runtime, [{"mcp-name", "counter"}], request_params, %{sub: principal})

        assert %{
                 "result" => %{
                   "events" => [%{"eventId" => ^id, "name" => "counter", "timestamp" => ^old_at}],
                   "cursor" => nil,
                   "truncated" => false,
                   "hasMore" => ^more?
                 }
               } = JSON.decode!(body)
      end

      assert %{status: 200, body: quiet} =
               http_poll(runtime, [{"mcp-name", "counter"}], params, %{sub: principal})

      assert %{"result" => %{"events" => [], "cursor" => nil, "truncated" => false}} =
               JSON.decode!(quiet)
    end
  end

  test "live poll sources cannot return a replay cursor or report a replay gap" do
    for batch <- [
          %{"events" => [], "cursor" => "next"},
          %{"events" => [], "cursor" => nil, "truncated" => true}
        ] do
      source = fn _, _ -> {:ok, batch} end
      runtime = runtime(events: [definition("counter", poll: {:live, source})])

      assert %{"error" => %{"code" => -32_603, "message" => "Invalid Events poll batch"}} =
               dispatch(runtime, "events/poll", %{"name" => "counter"})
    end
  end

  test "checks visibility, authorization and validity before reading the source" do
    receiver = self()
    should_not_read = fn _request, _context -> send(receiver, :source_read) end

    allow_west = fn
      %{"region" => "west"}, _context -> :ok
      %{"region" => _region}, _context -> :forbidden
    end

    {descriptor, callbacks} = definition("counter", authorize: allow_west, poll: should_not_read)
    descriptor = put_in(descriptor, ["inputSchema", "required"], ["region"])

    runtime =
      runtime(
        events: [
          {descriptor, callbacks},
          definition("hidden", visible?: fn _context -> false end, poll: should_not_read)
        ]
      )

    params = %{"name" => "counter", "arguments" => %{"region" => "east"}}
    assert %{"error" => %{"code" => -32_024}} = dispatch(runtime, "events/poll", params)

    assert %{"error" => %{"code" => -32_602}} =
             dispatch(runtime, "events/poll", %{params | "arguments" => %{"region" => false}})

    assert %{"error" => %{"code" => -32_602}} =
             dispatch(runtime, "events/poll", %{"name" => "counter"})

    assert %{"error" => %{"code" => -32_602}} =
             dispatch(runtime, "events/poll", Map.put(params, "maxEvents", 0))

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}} = hidden} =
             dispatch(runtime, "events/poll", %{params | "name" => "hidden"})

    assert %{"error" => ^hidden} =
             dispatch(runtime, "events/poll", %{params | "name" => "missing"})

    refute_received :source_read
  end

  test "returns an internal error for an over-limit or invalid batch" do
    batches = [
      %{"events" => [], "cursor" => nil},
      %{"events" => [@occurrence, @occurrence], "cursor" => "next"},
      %{"events" => [put_in(@occurrence, ["data", "count"], "bad")], "cursor" => "next"},
      %{"events" => [put_in(@occurrence, ["data", "unvalidated"], <<255>>)], "cursor" => "next"},
      %{"events" => [@occurrence], "cursor" => "prior"},
      %{"events" => [], "cursor" => "prior", "hasMore" => true},
      %{"events" => [], "cursor" => "prior", "truncated" => true}
    ]

    for batch <- batches do
      runtime =
        runtime(events: [definition("counter", poll: fn _, _ -> {:ok, batch} end)], max_events: 1)

      params = %{"name" => "counter", "cursor" => "prior"}

      assert %{"error" => %{"code" => -32_603, "message" => "Invalid Events poll batch"}} =
               dispatch(runtime, "events/poll", params)
    end
  end

  test "HTTP verifies the poll name before calling the source" do
    runtime = runtime(events: [definition("counter")])

    for headers <- [[], [{"mcp-name", "wrong"}]] do
      assert %{status: 400, body: body} = http_poll(runtime, headers)
      assert %{"error" => %{"code" => -32_020}} = JSON.decode!(body)
    end

    assert %{status: 200, body: body} = http_poll(runtime, [{"mcp-name", "counter"}])
    assert %{"result" => %{"events" => [], "cursor" => "head"}} = JSON.decode!(body)
  end

  test "HTTP rejects missing and invalid poll names as invalid parameters" do
    runtime = runtime(events: [definition("counter")])
    invalid_params = [%{}, %{"name" => nil}, %{"name" => ""}, %{"name" => 42}]

    for params <- invalid_params, headers <- [[], [{"mcp-name", "counter"}]] do
      assert %{status: 400, body: body} = http_poll(runtime, headers, params)
      assert %{"id" => 1, "error" => %{"code" => -32_602}} = JSON.decode!(body)
    end
  end

  test "HTTP returns an internal error for malformed UTF-8 from the source" do
    replies = [
      {:ok, %{"events" => [], "cursor" => <<255>>}},
      {:error, Snodo.Error.invalid_params("Invalid cursor", %{"detail" => <<255>>})}
    ]

    for reply <- replies do
      source = fn _request, _context -> reply end
      runtime = runtime(events: [definition("counter", poll: source)])

      assert %{status: 200, body: body} = http_poll(runtime, [{"mcp-name", "counter"}])
      assert %{"error" => %{"code" => -32_603}} = JSON.decode!(body)
    end
  end

  test "HTTP polls validate event arguments against the matching parameter header" do
    receiver = self()

    source = fn request, _context ->
      send(receiver, {:polled, request["arguments"]})
      {:ok, %{"events" => [], "cursor" => "head"}}
    end

    runtime = runtime(events: [annotated_definition("counter", poll: source)])
    arguments = %{"region" => "Région 1"}
    params = %{"name" => "counter", "arguments" => arguments}
    name_header = {"mcp-name", "counter"}
    encoded = "=?base64?" <> Base.encode64(arguments["region"]) <> "?="

    for headers <- [
          [name_header],
          [name_header, {"mcp-param-region", "wrong"}],
          [name_header, {"mcp-param-region", encoded}, {"Mcp-Param-Region", encoded}]
        ] do
      assert %{status: 400, body: body} = http_poll(runtime, headers, params)
      assert %{"error" => %{"code" => -32_020}} = JSON.decode!(body)
    end

    refute_received {:polled, _}

    assert %{status: 200, body: body} =
             http_poll(runtime, [name_header, {"Mcp-Param-Region", encoded}], params)

    assert %{"result" => %{"events" => [], "cursor" => "head"}} = JSON.decode!(body)
    assert_received {:polled, ^arguments}

    assert %{"result" => %{"cursor" => "head"}} = dispatch(runtime, "events/poll", params)
    assert_received {:polled, ^arguments}
  end

  test "the HTTP client mirrors annotated arguments from the discovered event schema" do
    runtime = runtime(events: [annotated_definition("counter")])
    listener = start_supervised!({StreamableHTTP.Server, runtime: runtime, port: 0})
    assert {:ok, client} = Client.connect({:http, StreamableHTTP.Server.url(listener)})

    try do
      assert {:ok, %{"events" => [%{"name" => "counter", "inputSchema" => schema}]}} =
               Client.request(client, "events/list")

      params = %{"name" => "counter", "arguments" => %{"region" => "Région 1"}}

      assert {:error, %Snodo.Error{code: -32_020}} =
               Client.request(client, "events/poll", params, extension: Events)

      assert {:ok, %{"events" => [], "cursor" => "head"}} =
               Client.request(client, "events/poll", params,
                 extension: Events,
                 argument_schema: schema
               )
    after
      Client.close(client)
    end
  end

  test "HTTP header failures preserve the caller's catalog visibility" do
    visible? = fn context -> context.auth == %{tenant: "west"} end
    runtime = runtime(events: [annotated_definition("private", visible?: visible?)])
    arguments = %{"region" => "west"}

    assert %{status: 200, body: hidden} =
             http_poll(
               runtime,
               [{"mcp-name", "private"}, {"mcp-param-region", "wrong"}],
               %{
                 "name" => "private",
                 "arguments" => arguments
               },
               %{tenant: "east"}
             )

    assert %{status: 200, body: missing} =
             http_poll(
               runtime,
               [{"mcp-name", "missing"}, {"mcp-param-region", "wrong"}],
               %{
                 "name" => "missing",
                 "arguments" => arguments
               },
               %{tenant: "east"}
             )

    assert hidden == missing
    assert %{"error" => %{"code" => -32_023}} = JSON.decode!(hidden)

    assert %{status: 400, body: visible} =
             http_poll(
               runtime,
               [{"mcp-name", "private"}, {"mcp-param-region", "wrong"}],
               %{
                 "name" => "private",
                 "arguments" => arguments
               },
               %{tenant: "west"}
             )

    assert %{"error" => %{"code" => -32_020}} = JSON.decode!(visible)
  end

  test "omitted optional arguments permit omission and validate a supplied mirror's encoding" do
    runtime = runtime(events: [annotated_definition("counter")])
    name_header = {"mcp-name", "counter"}

    assert %{status: 200, body: body} = http_poll(runtime, [name_header])
    assert %{"result" => %{"cursor" => "head"}} = JSON.decode!(body)

    assert %{status: 400, body: body} =
             http_poll(runtime, [name_header, {"mcp-param-region", "=?base64?%?="}])

    assert %{"error" => %{"code" => -32_020}} = JSON.decode!(body)
  end

  test "an event and a tool with the same name use their own parameter annotations" do
    router = Router.new() |> Router.register_tool(CounterTool)
    runtime = runtime([events: [annotated_definition("counter")]], router)
    params = %{"name" => "counter", "arguments" => %{"region" => "west"}}
    event_headers = [{"mcp-name", "counter"}, {"mcp-param-region", "west"}]
    tool_headers = [{"mcp-name", "counter"}, {"mcp-param-tool-region", "west"}]

    assert %{status: 200, body: event} = http_poll(runtime, event_headers, params)
    assert %{"result" => %{"cursor" => "head"}} = JSON.decode!(event)

    assert %{status: 200, body: tool} = http_request(runtime, "tools/call", params, tool_headers)
    assert %{"result" => %{"content" => [%{"text" => "tool"}]}} = JSON.decode!(tool)

    assert %{status: 400} = http_poll(runtime, tool_headers, params)
    assert %{status: 400} = http_request(runtime, "tools/call", params, event_headers)
  end

  test "rejects invalid input schema annotations when constructing the event catalog" do
    {descriptor, callbacks} = annotated_definition("counter")

    descriptor =
      put_in(descriptor, ["inputSchema", "properties", "region", "x-mcp-header"], "Bad Region")

    assert_raise ArgumentError, ~r/x-mcp-header/, fn ->
      Events.extension(events: [{descriptor, callbacks}])
    end
  end

  defp annotated_definition(name, overrides \\ []) do
    {descriptor, callbacks} = definition(name, overrides)

    {put_in(descriptor, ["inputSchema", "properties", "region", "x-mcp-header"], "Region"),
     callbacks}
  end

  defp definition(name, overrides \\ []) do
    descriptor = %{"name" => name, "inputSchema" => @arguments, "payloadSchema" => @payload}

    callbacks = [
      authorize: fn _arguments, _context -> :ok end,
      poll: fn _request, _context -> {:ok, %{"events" => [], "cursor" => "head"}} end
    ]

    {descriptor, Keyword.merge(callbacks, overrides)}
  end

  defp runtime(opts, router \\ Router.new()) do
    Server.Runtime.new(
      router: router,
      protocols: [V2026_07_28],
      server_info: %{"name" => "events", "version" => "1"},
      extensions: [Events.extension(opts)]
    )
  end

  defp request(method, params) do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", V2026_07_28.request_metadata(%{}))
    }
  end

  defp dispatch(runtime, method, params \\ %{}) do
    assert {:ok, response} =
             Server.dispatch(runtime, request(method, params), %TransportContext{
               transport: :direct
             })

    response
  end

  defp http_poll(runtime, headers, params \\ %{"name" => "counter"}, auth \\ nil) do
    http_request(runtime, "events/poll", params, headers, auth)
  end

  defp http_request(runtime, method, params, headers, auth \\ nil) do
    request = %StreamableHTTP.Request{
      method: "POST",
      path: "/mcp",
      headers: [
        {"accept", "application/json, text/event-stream"},
        {"content-type", "application/json"},
        {"mcp-method", method},
        {"mcp-protocol-version", "2026-07-28"} | headers
      ],
      body: JSON.encode!(request(method, params))
    }

    case StreamableHTTP.prepare(runtime, request) do
      {:ok, prepared} ->
        if method == "events/poll", do: assert(prepared.policy.stream_mode == :json)
        StreamableHTTP.execute(runtime, put_in(prepared.transport.metadata[:auth], auth))

      {:response, response} ->
        response
    end
  end
end
