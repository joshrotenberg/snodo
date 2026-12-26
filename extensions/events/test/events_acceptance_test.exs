defmodule Snodo.Extensions.EventsAcceptanceTest do
  use ExUnit.Case, async: true

  alias Snodo.Extensions.Events
  alias Snodo.Protocol.V2026_07_28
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

    assert %{"error" => %{"code" => -32_023} = hidden} =
             dispatch(runtime, "events/poll", %{params | "name" => "hidden"})

    assert %{"error" => ^hidden} =
             dispatch(runtime, "events/poll", %{params | "name" => "missing"})

    refute_received :source_read
  end

  test "returns an internal error for an over-limit or invalid batch" do
    batches = [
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

  test "rejects input schema annotations until event parameter headers are supported" do
    {descriptor, callbacks} = definition("counter")

    descriptor =
      put_in(descriptor, ["inputSchema", "properties", "region", "x-mcp-header"], "Region")

    assert_raise ArgumentError, ~r/x-mcp-header/, fn ->
      Events.extension(events: [{descriptor, callbacks}])
    end
  end

  defp definition(name, overrides \\ []) do
    descriptor = %{"name" => name, "inputSchema" => @arguments, "payloadSchema" => @payload}

    callbacks = [
      authorize: fn _arguments, _context -> :ok end,
      poll: fn _request, _context -> {:ok, %{"events" => [], "cursor" => "head"}} end
    ]

    {descriptor, Keyword.merge(callbacks, overrides)}
  end

  defp runtime(opts) do
    Server.Runtime.new(
      router: Snodo.Router.new(),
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

  defp http_poll(runtime, headers) do
    StreamableHTTP.handle(runtime, %StreamableHTTP.Request{
      method: "POST",
      path: "/mcp",
      headers: [
        {"accept", "application/json, text/event-stream"},
        {"content-type", "application/json"},
        {"mcp-method", "events/poll"},
        {"mcp-protocol-version", "2026-07-28"} | headers
      ],
      body: JSON.encode!(request("events/poll", %{"name" => "counter"}))
    })
  end
end
