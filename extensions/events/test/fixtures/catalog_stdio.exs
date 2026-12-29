defmodule SnodoEventsTest.CatalogFixture do
  @moduledoc false

  alias Snodo.Extensions.Events
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Router
  alias Snodo.Subscription.Hub

  @behaviour Snodo.Instrumentation

  @impl true
  def handle_event(
        [:snodo, :subscription, :close],
        %{subscriptions: remaining},
        %{reason: reason},
        observer
      )
      when reason in [:cancelled, :disconnected] do
    send(observer, {
      :subscription_closed,
      %{"stream" => "listener", "remaining" => remaining, "reason" => Atom.to_string(reason)}
    })
  end

  def handle_event(_name, _measurements, _metadata, _observer), do: :ok

  def observe_close do
    report =
      receive do
        {:subscription_closed, report} ->
          report

        {:push_closed, relay, report} ->
          # The relay releases its subscription slot after the source close callback.
          monitor = Process.monitor(relay)

          receive do
            {:DOWN, ^monitor, :process, ^relay, _reason} -> report
          end
      end

    receive do
      {:await_close, caller, ref} -> send(caller, {ref, report})
    end
  end

  def await_close(observer) do
    ref = make_ref()
    send(observer, {:await_close, self(), ref})

    receive do
      {^ref, report} -> {:ok, report}
    after
      2_000 -> {:error, :timeout}
    end
  end

  def runtime_options(events_opts) do
    [
      router: Router.new(),
      protocols: [V2026_07_28],
      server_info: %{"name" => "events-list-change", "version" => "1"},
      extensions: [Events.extension(events_opts)]
    ]
  end

  def definition(visible?) do
    {descriptor("catalog.ready"),
     visible?: visible?,
     authorize: fn _, _ -> :ok end,
     poll: fn _, _ -> {:ok, %{"events" => [], "cursor" => "head"}} end}
  end

  def publication_state, do: %{visible?: false, published?: false, waiter: nil}

  def network_events(publication, observer) do
    [
      definition(fn _context -> Agent.get(publication, & &1.visible?) end),
      {descriptor("feed.changed"),
       authorize: fn _, _ -> :ok end, push: {__MODULE__.Feed, {publication, observer}}}
    ]
  end

  defp descriptor(name) do
    %{
      "name" => name,
      "inputSchema" => %{"type" => "object"},
      "payloadSchema" => %{"type" => "object"}
    }
  end

  def reveal(hub, availability) do
    Agent.update(availability, fn false -> true end)
    Hub.publish(hub, Events.list_changed_event())
  end

  def reveal_for_network(hub, publication) do
    assert_listeners_open(hub)
    :ok = Agent.update(publication, &%{&1 | visible?: true})
    {:ok, report} = Hub.publish(hub, Events.list_changed_event())

    waiter =
      Agent.get_and_update(publication, fn state ->
        {state.waiter, %{state | published?: true, waiter: nil}}
      end)

    if waiter, do: send(waiter, :catalog_published)
    {:ok, report}
  end

  def complete_listeners(hub) do
    assert_listeners_open(hub)
    Hub.complete(hub)
  end

  defp assert_listeners_open(hub) do
    %{subscriptions: 2, closing: 0} = Hub.stats(hub)
    :ok
  end

  defmodule Feed do
    @moduledoc false
    @behaviour Events.PushSource

    @impl true
    def open(_request, context, _options) do
      {:ok, %{"cursor" => "origin"}, {context.request_id, :atomics.new(1, [])}}
    end

    @impl true
    def next({_id, pulls}, {publication, _observer}) do
      case :atomics.add_get(pulls, 1, 1) do
        1 ->
          event("before-catalog", "first")

        2 ->
          await_publication(publication)
          event("after-catalog", "second")

        3 ->
          :closed
      end
    end

    @impl true
    def close({id, _pulls}, reason, {_publication, observer}) do
      send(observer, {
        :push_closed,
        self(),
        %{"stream" => "push", "id" => id, "reason" => reason_name(reason)}
      })

      :ok
    end

    defp reason_name({reason, _detail}), do: reason_name(reason)
    defp reason_name(reason) when is_atom(reason), do: Atom.to_string(reason)

    defp await_publication(publication) do
      waiter = self()

      wait? =
        Agent.get_and_update(publication, fn
          %{published?: true} = state -> {false, state}
          state -> {true, %{state | waiter: waiter}}
        end)

      if wait? do
        receive do
          :catalog_published -> :ok
        end
      end
    end

    defp event(id, cursor) do
      {:event,
       %{
         "eventId" => id,
         "cursor" => cursor,
         "timestamp" => "2026-12-29T00:00:00Z",
         "data" => %{}
       }}
    end
  end

  defmodule Control do
    @moduledoc false

    use Snodo.Tool,
      name: "catalog_control",
      description: "Reveal the catalog, observe cancellation, or complete listeners"

    input_schema(%{
      "type" => "object",
      "properties" => %{"operation" => %{"enum" => ["reveal", "await-close", "complete"]}},
      "required" => ["operation"]
    })

    @impl true
    def call(%{"operation" => "reveal"}, _context) do
      {hub, publication, _observer} = Agent.get(__MODULE__, & &1)

      {:ok, %{matched: matched}} =
        SnodoEventsTest.CatalogFixture.reveal_for_network(hub, publication)

      {:ok, Snodo.Result.structured(%{"matched" => matched})}
    end

    def call(%{"operation" => "await-close"}, _context) do
      {_hub, _publication, observer} = Agent.get(__MODULE__, & &1)
      {:ok, report} = SnodoEventsTest.CatalogFixture.await_close(observer)
      {:ok, Snodo.Result.structured(report)}
    end

    def call(%{"operation" => "complete"}, _context) do
      {hub, _publication, _observer} = Agent.get(__MODULE__, & &1)
      :ok = SnodoEventsTest.CatalogFixture.complete_listeners(hub)
      {:ok, Snodo.Result.text("completed")}
    end
  end
end

if match?(["--serve-catalog" | _], System.argv()) do
  alias Snodo.Router
  alias Snodo.Server.Runtime
  alias Snodo.Subscription.Hub
  alias SnodoEventsTest.CatalogFixture
  alias SnodoEventsTest.CatalogFixture.Control

  {:ok, _apps} = Application.ensure_all_started(:snodo_events)
  {:ok, observer} = Task.start_link(&CatalogFixture.observe_close/0)
  {:ok, hub} = Hub.start_link(instrumentation: {CatalogFixture, observer})
  {:ok, publication} = Agent.start_link(&CatalogFixture.publication_state/0)
  {:ok, _control} = Agent.start_link(fn -> {hub, publication, observer} end, name: Control)

  opts =
    CatalogFixture.runtime_options(
      list_changed: true,
      events: CatalogFixture.network_events(publication, observer)
    )

  runtime =
    Runtime.new(
      Keyword.merge(opts,
        router: Router.register_tool(Router.new(), Control),
        subscription_source: Hub.source(hub)
      )
    )

  transport_opts =
    case System.argv() do
      ["--serve-catalog"] -> []
      ["--serve-catalog", limit] -> [max_subscriptions: String.to_integer(limit)]
    end

  :ok = Snodo.Transport.Stdio.serve(runtime, transport_opts)
end
