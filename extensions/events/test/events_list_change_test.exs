defmodule Snodo.Extensions.EventsListChangeTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Client.Subscription
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.Webhook.SubscriptionStore
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Router
  alias Snodo.Server.Runtime
  alias Snodo.Subscription.Hub

  @id "io.modelcontextprotocol/events"
  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @filter %{"eventsListChanged" => true}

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
        events: [definition(fn _context -> Agent.get(availability, & &1) end)]
      )

    {:ok, client} = Client.direct(runtime, client_capabilities: %{"extensions" => %{@id => %{}}})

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

    Agent.update(availability, fn false -> true end)
    assert {:ok, %{matched: 1}} = Hub.publish(hub, Events.list_changed_event())

    assert {:notification, "notifications/events/list_changed", params} =
             Subscription.next(subscription, 1_000)

    assert params == %{"_meta" => %{@subscription_id => subscription.id}}

    assert {:ok, %{"events" => [%{"name" => "catalog.ready"}]}} =
             Client.request(client, "events/list")
  end

  test "a catalog without the option omits the filter and rejects malformed values" do
    {hub, runtime} = runtime(events: [])
    {:ok, client} = Client.direct(runtime, client_capabilities: %{"extensions" => %{@id => %{}}})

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
        Runtime.new(runtime_options(events_opts) ++ runtime_opts)
      end
    end
  end

  test "rejects non-boolean listChanged in explicit Events capabilities" do
    hub = start_supervised!(Hub)

    assert_raise ArgumentError, "Events listChanged capability must be a boolean", fn ->
      Runtime.new(
        runtime_options(events: []) ++
          [
            subscription_source: Hub.source(hub),
            capabilities: %{"extensions" => %{@id => %{"listChanged" => "true"}}}
          ]
      )
    end
  end

  defp runtime(events_opts) do
    hub = start_supervised!(Hub)
    {hub, Runtime.new(runtime_options(events_opts) ++ [subscription_source: Hub.source(hub)])}
  end

  defp runtime_options(events_opts) do
    [
      router: Router.new(),
      protocols: [V2026_07_28],
      server_info: %{"name" => "events-list-change", "version" => "1"},
      extensions: [Events.extension(events_opts)]
    ]
  end

  defp definition(visible?) do
    descriptor = %{
      "name" => "catalog.ready",
      "inputSchema" => %{"type" => "object"},
      "payloadSchema" => %{"type" => "object"}
    }

    {descriptor,
     visible?: visible?,
     authorize: fn _, _ -> :ok end,
     poll: fn _, _ -> {:ok, %{"events" => [], "cursor" => "head"}} end}
  end
end
