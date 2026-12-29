defmodule SnodoEventsTest.CatalogFixture do
  @moduledoc false

  alias Snodo.Extensions.Events
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Router
  alias Snodo.Subscription.Hub

  def runtime_options(events_opts) do
    [
      router: Router.new(),
      protocols: [V2026_07_28],
      server_info: %{"name" => "events-list-change", "version" => "1"},
      extensions: [Events.extension(events_opts)]
    ]
  end

  def definition(visible?) do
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

  def reveal(hub, availability) do
    Agent.update(availability, fn false -> true end)
    Hub.publish(hub, Events.list_changed_event())
  end

  def reveal_and_complete(hub, availability) do
    {:ok, report} = reveal(hub, availability)
    :ok = Hub.complete(hub)
    {:ok, report}
  end

  defmodule Reveal do
    @moduledoc false
    use Snodo.Tool, name: "reveal_catalog", description: "Expose the event and notify listeners"

    @impl true
    def call(_arguments, _context) do
      {hub, availability} = Agent.get(__MODULE__, & &1)

      {:ok, %{matched: matched}} =
        SnodoEventsTest.CatalogFixture.reveal_and_complete(hub, availability)

      {:ok, Snodo.Result.structured(%{"matched" => matched})}
    end
  end
end

if System.argv() == ["--serve-catalog"] do
  alias Snodo.Router
  alias Snodo.Server.Runtime
  alias Snodo.Subscription.Hub
  alias SnodoEventsTest.CatalogFixture
  alias SnodoEventsTest.CatalogFixture.Reveal

  {:ok, _apps} = Application.ensure_all_started(:snodo_events)
  {:ok, hub} = Hub.start_link()
  {:ok, availability} = Agent.start_link(fn -> false end)
  {:ok, _control} = Agent.start_link(fn -> {hub, availability} end, name: Reveal)

  opts =
    CatalogFixture.runtime_options(
      list_changed: true,
      events: [CatalogFixture.definition(fn _context -> Agent.get(availability, & &1) end)]
    )

  runtime =
    Runtime.new(
      Keyword.merge(opts,
        router: Router.register_tool(Router.new(), Reveal),
        subscription_source: Hub.source(hub)
      )
    )

  :ok = Snodo.Transport.Stdio.serve(runtime)
end
