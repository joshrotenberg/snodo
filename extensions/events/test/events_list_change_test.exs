Code.require_file("fixtures/catalog_stdio.exs", __DIR__)

defmodule Snodo.Extensions.EventsListChangeTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Client.Subscription
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.Client, as: EventsClient
  alias Snodo.Extensions.Events.Webhook.SubscriptionStore
  alias Snodo.Server.Runtime
  alias Snodo.Subscription.Hub
  alias Snodo.Transport.StreamableHTTP.Server
  alias SnodoEventsTest.CatalogFixture

  @id "io.modelcontextprotocol/events"
  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @filter %{"eventsListChanged" => true}
  @client_capabilities %{"extensions" => %{@id => %{}}}
  @stdio_fixture Path.join(__DIR__, "fixtures/catalog_stdio.exs")

  test "an opted-in listener can refresh its catalog after a visibility change" do
    store = start_supervised!(SubscriptionStore)
    availability = start_supervised!({Agent, fn -> false end})

    webhooks = [
      store: store,
      get_principal: fn _context -> :anonymous end,
      open: fn _, _, _ -> flunk("a catalog listener must not open a webhook") end
    ]

    {hub, runtime} =
      runtime(
        list_changed: true,
        webhooks: webhooks,
        events: [CatalogFixture.definition(fn _context -> Agent.get(availability, & &1) end)]
      )

    {:ok, client} = Client.direct(runtime, client_capabilities: @client_capabilities)

    assert {:ok, %{"capabilities" => %{"extensions" => %{@id => %{"listChanged" => true}}}}} =
             Client.discover(client)

    assert {:ok, %{"events" => []}} = Client.request(client, "events/list")
    assert {:ok, subscription} = Client.listen(client, @filter)
    assert subscription.accepted == @filter

    assert {:ok, unselected} = Client.listen(client, %{"eventsListChanged" => false})
    assert unselected.accepted == %{}
    {:ok, undeclared} = Client.direct(runtime)
    assert {:ok, unnegotiated} = Client.listen(undeclared, @filter)
    assert unnegotiated.accepted == %{}

    assert {:ok, %{matched: 1}} = CatalogFixture.reveal(hub, availability)

    assert {:notification, "notifications/events/list_changed", params} =
             Subscription.next(subscription, 1_000)

    assert params == %{"_meta" => %{@subscription_id => subscription.id}}

    assert {:ok, %{"events" => [%{"name" => "catalog.ready"}]}} =
             Client.request(client, "events/list")
  end

  for transport <- [:stdio, :http] do
    @tag transport: transport
    test "cancelling Events push frees a shared subscription slot over #{transport}", %{
      transport: transport
    } do
      {client, reveal, complete, await_close} = connect_catalog(transport, max_subscriptions: 2)

      try do
        assert {:ok, %{"events" => [%{"name" => "feed.changed"} = feed]}} =
                 Client.request(client, "events/list")

        assert {:ok, selected} = Client.listen(client, @filter)
        assert selected.accepted == @filter
        push = open_feed(client, feed)
        selected_id = selected.id
        push_id = push.id
        assert selected_id != push_id

        assert_push_capacity(client, feed)

        assert {:error,
                %Snodo.Error{code: -32_603, message: "Server subscription capacity exhausted"}} =
                 Client.listen(client, @filter)

        assert :ok = Subscription.close(push)
        reason = close_reason(transport)

        assert {:ok, %{"stream" => "push", "id" => ^push_id, "reason" => ^reason}} =
                 await_close.()

        assert {:ok, replacement} = Client.listen(client, %{"eventsListChanged" => false})
        assert replacement.accepted == %{}
        assert replacement.id not in [selected_id, push_id]
        assert_push_capacity(client, feed)

        assert :ok = reveal.()

        assert {:notification, "notifications/events/list_changed",
                %{"_meta" => %{@subscription_id => ^selected_id}}} =
                 Subscription.next(selected, 1_000)

        assert :ok = complete.()
        assert {:closed, :complete} = Subscription.next(selected, 1_000)
        assert {:closed, :complete} = Subscription.next(replacement, 1_000)
      after
        Client.close(client)
      end
    end

    @tag transport: transport
    test "cancelling one catalog listener leaves the other listener and push active over #{transport}",
         %{
           transport: transport
         } do
      {client, reveal, complete, await_close} = connect_catalog(transport)

      try do
        assert {:ok, %{"capabilities" => %{"extensions" => %{@id => %{"listChanged" => true}}}}} =
                 Client.discover(client)

        assert {:ok, %{"events" => [%{"name" => "feed.changed"} = feed]}} =
                 Client.request(client, "events/list")

        assert {:ok, selected} = Client.listen(client, @filter)
        assert selected.accepted == @filter
        assert {:ok, cancelled} = Client.listen(client, @filter)
        assert cancelled.accepted == @filter
        assert {:ok, unselected} = Client.listen(client, %{"eventsListChanged" => false})
        assert unselected.accepted == %{}

        push = open_feed(client, feed)
        selected_id = selected.id
        push_id = push.id
        assert length(Enum.uniq([selected_id, cancelled.id, unselected.id, push_id])) == 4

        assert :ok = Subscription.close(cancelled)

        assert {:closed, {:error, %Snodo.Error{kind: :transport}}} =
                 Subscription.next(cancelled, 1_000)

        reason = close_reason(transport)

        assert {:ok, %{"stream" => "listener", "remaining" => 2, "reason" => ^reason}} =
                 await_close.()

        assert :ok = reveal.()

        assert {:notification, "notifications/events/list_changed",
                %{"_meta" => %{@subscription_id => ^selected_id}}} =
                 Subscription.next(selected, 1_000)

        assert {:notification, "notifications/events/event",
                %{
                  "eventId" => "after-catalog",
                  "cursor" => "second",
                  "_meta" => %{@subscription_id => ^push_id}
                }} = Subscription.next(push, 1_000)

        assert :ok = complete.()
        assert {:closed, :complete} = Subscription.next(selected, 1_000)
        assert {:closed, :complete} = Subscription.next(unselected, 1_000)
        assert {:closed, :complete} = Subscription.next(push, 1_000)

        assert {:ok, %{"events" => [%{"name" => "catalog.ready"}, ^feed]}} =
                 Client.request(client, "events/list")
      after
        Client.close(client)
      end
    end

    @tag transport: transport
    test "cancelling Events push leaves catalog listeners active over #{transport}", %{
      transport: transport
    } do
      {client, reveal, complete, await_close} = connect_catalog(transport)

      try do
        assert {:ok, %{"events" => [%{"name" => "feed.changed"} = feed]}} =
                 Client.request(client, "events/list")

        assert {:ok, selected} = Client.listen(client, @filter)
        assert selected.accepted == @filter
        assert {:ok, unselected} = Client.listen(client, %{"eventsListChanged" => false})
        assert unselected.accepted == %{}
        push = open_feed(client, feed)
        push_id = push.id
        selected_id = selected.id
        assert length(Enum.uniq([selected_id, unselected.id, push_id])) == 3

        assert :ok = Subscription.close(push)

        assert {:closed, {:error, %Snodo.Error{kind: :transport}}} =
                 Subscription.next(push, 1_000)

        reason = close_reason(transport)

        assert {:ok, %{"stream" => "push", "id" => ^push_id, "reason" => ^reason}} =
                 await_close.()

        assert :ok = reveal.()

        assert {:notification, "notifications/events/list_changed",
                %{"_meta" => %{@subscription_id => ^selected_id}}} =
                 Subscription.next(selected, 1_000)

        assert :ok = complete.()
        assert {:closed, :complete} = Subscription.next(selected, 1_000)
        assert {:closed, :complete} = Subscription.next(unselected, 1_000)

        assert {:ok, %{"events" => [%{"name" => "catalog.ready"}, ^feed]}} =
                 Client.request(client, "events/list")
      after
        Client.close(client)
      end
    end
  end

  test "a catalog without the option omits the filter and rejects malformed values" do
    {hub, runtime} = runtime(events: [])
    {:ok, client} = Client.direct(runtime, client_capabilities: @client_capabilities)

    assert {:ok, %{"capabilities" => %{"extensions" => %{@id => %{}}}}} =
             Client.discover(client)

    assert {:ok, subscription} = Client.listen(client, @filter)
    assert subscription.accepted == %{}

    assert {:error, %Snodo.Error{code: -32_602}} =
             Client.listen(client, %{"eventsListChanged" => "true"})

    assert {:ok, %{matched: 0}} = Hub.publish(hub, Events.list_changed_event())

    assert_raise ArgumentError, "Events list_changed must be a boolean", fn ->
      Events.extension(events: [], list_changed: :enabled)
    end
  end

  test "rejects both derived and explicit list-change capability without a subscription source" do
    for {events_opts, runtime_opts} <- [
          {[events: [], list_changed: true], []},
          {[events: []], [capabilities: %{"extensions" => %{@id => %{"listChanged" => true}}}]}
        ] do
      assert_raise ArgumentError, ~r/requires a configured subscription_source/, fn ->
        Runtime.new(CatalogFixture.runtime_options(events_opts) ++ runtime_opts)
      end
    end
  end

  test "rejects non-boolean listChanged in explicit Events capabilities" do
    hub = start_supervised!(Hub)

    assert_raise ArgumentError, "Events listChanged capability must be a boolean", fn ->
      Runtime.new(
        CatalogFixture.runtime_options(events: []) ++
          [
            subscription_source: Hub.source(hub),
            capabilities: %{"extensions" => %{@id => %{"listChanged" => "true"}}}
          ]
      )
    end
  end

  defp open_feed(client, feed) do
    assert {:ok, push} =
             Client.open_stream(
               client,
               "events/stream",
               %{"name" => feed["name"], "arguments" => %{}},
               extension: Events,
               decode: &decode_push_frame/3
             )

    push_id = push.id

    assert {:notification, "notifications/events/event",
            %{
              "eventId" => "before-catalog",
              "cursor" => "first",
              "_meta" => %{@subscription_id => ^push_id}
            }} = Subscription.next(push, 1_000)

    push
  end

  defp close_reason(:stdio), do: "cancelled"
  defp close_reason(:http), do: "disconnected"

  defp assert_push_capacity(client, feed) do
    assert {:error, %Snodo.Error{code: -32_025, data: %{"limit" => "subscriptions", "max" => 2}}} =
             EventsClient.open_push(client, feed, %{})
  end

  # Deliver every notification on the push response so the test sees misrouted methods.
  defp decode_push_frame(:opening, id, %{
         "method" => "notifications/events/active",
         "params" => %{"_meta" => %{@subscription_id => id}} = params
       }),
       do: {:acknowledge, params}

  defp decode_push_frame(_phase, _id, %{"method" => method, "params" => params})
       when is_binary(method) and is_map(params),
       do: {:notification, method, params}

  defp decode_push_frame(_phase, _id, %{"method" => _method} = message) do
    {:error,
     Snodo.Client.Transport.connection_error("Malformed notification on Events push", message)}
  end

  defp decode_push_frame(_phase, _id, _message), do: :ignore

  defp runtime(events_opts, hub_opts \\ []) do
    hub = start_supervised!({Hub, hub_opts})

    {hub,
     Runtime.new(
       CatalogFixture.runtime_options(events_opts) ++ [subscription_source: Hub.source(hub)]
     )}
  end

  defp connect_catalog(transport, opts \\ [])

  defp connect_catalog(:http, opts) do
    publication = start_supervised!({Agent, &CatalogFixture.publication_state/0})
    observer = start_supervised!({Task, &CatalogFixture.observe_close/0})

    {hub, runtime} =
      runtime(
        [list_changed: true, events: CatalogFixture.network_events(publication, observer)],
        instrumentation: {CatalogFixture, observer}
      )

    server = start_supervised!({Server, [runtime: runtime, port: 0] ++ opts})

    {:ok, client} =
      Client.connect({:http, Server.url(server)}, client_capabilities: @client_capabilities)

    {client,
     fn ->
       assert {:ok, %{matched: 1}} = CatalogFixture.reveal_for_network(hub, publication)
       :ok
     end, fn -> CatalogFixture.complete_listeners(hub) end,
     fn -> CatalogFixture.await_close(observer) end}
  end

  defp connect_catalog(:stdio, opts) do
    elixir = System.find_executable("elixir")
    core = Snodo.Client |> :code.which() |> List.to_string() |> Path.dirname()
    events = Path.expand(Mix.Project.compile_path())

    arguments =
      case Keyword.fetch(opts, :max_subscriptions) do
        {:ok, limit} -> ["--serve-catalog", Integer.to_string(limit)]
        :error -> ["--serve-catalog"]
      end

    {:ok, client} =
      Client.connect(
        {:stdio, elixir, ["-pa", core, "-pa", events, @stdio_fixture | arguments]},
        client_capabilities: @client_capabilities
      )

    {client,
     fn ->
       assert {:ok, %{"structuredContent" => %{"matched" => 1}}} =
                Client.call_tool(client, "catalog_control", %{"operation" => "reveal"})

       :ok
     end,
     fn ->
       assert {:ok, %{"content" => [%{"type" => "text", "text" => "completed"}]}} =
                Client.call_tool(client, "catalog_control", %{"operation" => "complete"})

       :ok
     end,
     fn ->
       with {:ok, %{"structuredContent" => report}} <-
              Client.call_tool(client, "catalog_control", %{"operation" => "await-close"}) do
         {:ok, report}
       end
     end}
  end
end
