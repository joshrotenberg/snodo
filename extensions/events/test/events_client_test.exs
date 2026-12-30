defmodule Snodo.Extensions.EventsClientTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Client.Subscription
  alias Snodo.Error
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.Client, as: EventsClient

  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @schema %{
    "type" => "object",
    "properties" => %{"region" => %{"type" => "string", "x-mcp-header" => "Region"}}
  }
  @descriptor %{
    "name" => "regional.changed",
    "inputSchema" => @schema,
    "delivery" => ["poll", "push"]
  }
  @discovery %{
    "supportedVersions" => ["2026-07-28"],
    "capabilities" => %{"extensions" => %{"io.modelcontextprotocol/events" => %{}}}
  }

  defmodule Probe do
    @behaviour Snodo.Client.Transport

    @impl true
    def connect(state, _opts), do: {:ok, state}

    @impl true
    def request({test, discovery}, %{"id" => id, "method" => "server/discover"}, opts) do
      send(test, {:discovery, opts})
      result = if is_function(discovery, 0), do: discovery.(), else: discovery
      {:ok, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}
    end

    def request({test, _discovery}, %{"id" => id, "method" => method}, _opts) do
      send(test, {:request, method})
      {:ok, %{"jsonrpc" => "2.0", "id" => id, "result" => %{"resultType" => "complete"}}}
    end

    @impl true
    def open_stream({test, _discovery}, %{"id" => id} = message, opts) do
      send(test, {:stream, message, opts})
      decode = Keyword.fetch!(opts, :decode)

      grant = %{
        "method" => "notifications/events/active",
        "params" => %{
          "heartbeatMs" => 5_000,
          "_meta" => %{"io.modelcontextprotocol/subscriptionId" => id}
        }
      }

      {:acknowledge, accepted} = decode.(:opening, id, grant)
      {:ok, accepted, test}
    end

    @impl true
    def close(_state), do: :ok
  end

  test "discovery gates the request and the descriptor supplies its HTTP mirrors" do
    client = connect()
    arguments = %{"region" => "Région 1"}

    assert {:ok, %Subscription{id: id, accepted: %{"heartbeatMs" => 5_000} = grant}} =
             EventsClient.open_push(client, @descriptor, arguments,
               cursor: "before",
               max_age_ms: 500,
               heartbeat_ms: 5_000,
               timeout: 700,
               max_buffer: 2,
               overflow: :drop_newest
             )

    refute Map.has_key?(grant, "cursor")
    assert_receive {:discovery, discovery_options}
    assert discovery_options[:timeout] == 700

    assert_receive {:stream, %{"id" => ^id, "method" => "events/stream", "params" => params},
                    opts}

    assert %{
             "name" => "regional.changed",
             "arguments" => ^arguments,
             "cursor" => "before",
             "maxAgeMs" => 500,
             "heartbeatMs" => 5_000
           } = params

    assert opts[:extension] == Events
    assert opts[:argument_schema] == @schema
    assert opts[:timeout] == 700
    assert opts[:max_buffer] == 2
    assert opts[:overflow] == :drop_newest
  end

  test "refuses to send a stream request without the extension on the selected version" do
    for discovery <- [
          %{@discovery | "capabilities" => %{}},
          %{@discovery | "supportedVersions" => ["2025-11-25"]}
        ] do
      assert {:error, %Error{code: -32_601}} =
               EventsClient.open_push(connect(discovery), @descriptor, %{})

      assert_receive {:discovery, _options}
      refute_received {:stream, _message, _options}
    end
  end

  test "refuses webhook requests before sending them if the server did not advertise Events" do
    client = connect(%{@discovery | "capabilities" => %{}})

    assert {:error, %Error{code: -32_601, data: %{"method" => "events/subscribe"}}} =
             EventsClient.subscribe_webhook(client, %{})

    assert {:error, %Error{code: -32_601, data: %{"method" => "events/unsubscribe"}}} =
             EventsClient.unsubscribe_webhook(client, %{})

    refute_received {:request, _method}
  end

  test "webhook requests can bypass a cached discovery result without Events" do
    without_events =
      @discovery
      |> Map.put("capabilities", %{})
      |> Map.merge(%{"cacheScope" => "public", "ttlMs" => 60_000})

    discovery = start_supervised!({Agent, fn -> without_events end})
    client = connect(fn -> Agent.get(discovery, & &1) end, cache: true)

    assert {:error, %Error{code: -32_601}} = EventsClient.subscribe_webhook(client, %{})
    assert_receive {:discovery, _opts}
    Agent.update(discovery, fn _ -> @discovery end)

    assert {:error, %Error{code: -32_601}} = EventsClient.unsubscribe_webhook(client, %{})
    refute_received {:discovery, _opts}
    refute_received {:request, _method}

    assert {:ok, _} = EventsClient.subscribe_webhook(client, %{}, bypass_cache: true)
    assert_receive {:discovery, _opts}
    assert_receive {:request, "events/subscribe"}

    assert {:ok, _} = EventsClient.unsubscribe_webhook(client, %{}, bypass_cache: true)
    assert_receive {:discovery, _opts}
    assert_receive {:request, "events/unsubscribe"}
  end

  test "rejects a poll-only descriptor and malformed options locally" do
    client = connect()

    assert {:error,
            %Error{code: -32_602, message: "The Events descriptor does not offer push delivery"}} =
             EventsClient.open_push(client, %{@descriptor | "delivery" => ["poll"]}, %{})

    assert {:error, %Error{code: -32_602}} =
             EventsClient.open_push(client, @descriptor, %{}, heartbeat_ms: 0)

    refute_received {:discovery, _options}
  end

  test "classifies correlated, recoverable, and terminal notifications by phase" do
    assert {:ok, %Subscription{id: id}} = EventsClient.open_push(connect(), @descriptor, %{})
    assert_receive {:stream, _request, opts}
    decode = opts[:decode]

    gap = %{"cursor" => nil, "truncated" => true, "heartbeatMs" => 5_000}
    active = frame(id, "active", gap)
    active_params = active["params"]
    assert {:acknowledge, ^active_params} = decode.(:opening, id, active)

    assert {:notification, "notifications/events/active", ^active_params} =
             decode.(:open, id, active)

    assert :ignore = decode.(:opening, id, frame(id + 1, "active", gap))
    assert :ignore = decode.(:open, id, frame(id, "list_changed", %{}))

    assert {:error, %Error{kind: :transport}} =
             decode.(:opening, id, frame(id, "active", %{"heartbeatMs" => 0}))

    error = %{"code" => -32_024, "message" => "Forbidden", "data" => %{"reason" => "revoked"}}

    for name <- ["event", "heartbeat", "error"] do
      notification = frame(id, name, %{"cursor" => "after", "error" => error})
      %{"method" => method, "params" => params} = notification
      assert :ignore = decode.(:opening, id, notification)
      assert {:notification, ^method, ^params} = decode.(:open, id, notification)
    end

    termination = frame(id, "terminated", %{"error" => error})
    params = termination["params"]

    assert {:terminate, "notifications/events/terminated", ^params,
            %Error{code: -32_024, message: "Forbidden", data: %{"reason" => "revoked"}}} =
             decode.(:open, id, termination)
  end

  defp connect(discovery \\ @discovery, opts \\ []) do
    {:ok, client} =
      Client.connect({Probe, {self(), discovery}}, Keyword.put(opts, :protocol, "2026-07-28"))

    client
  end

  defp frame(id, kind, params) do
    %{
      "method" => "notifications/events/" <> kind,
      "params" => Map.put(params, "_meta", %{@subscription_id => id})
    }
  end
end
