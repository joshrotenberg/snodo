project = Path.expand("../..", __DIR__)

core_ebin = System.get_env("SNODO_EBIN") || Path.join(project, "_build/dev/lib/snodo/ebin")

events_ebin =
  System.get_env("SNODO_EVENTS_EBIN") ||
    Path.join(project, "extensions/events/_build/dev/lib/snodo_events/ebin")

for ebin <- [core_ebin, events_ebin] do
  unless File.dir?(ebin),
    do: raise("no compiled code at #{ebin}; see interop/official_python/README.md")

  Code.prepend_path(ebin)
end

{:ok, _apps} = Application.ensure_all_started(:snodo)

alias Snodo.Client
alias Snodo.Client.Subscription
alias Snodo.Extensions.Events
alias Snodo.Extensions.Events.Client, as: EventsClient

{transport, target, delivery} =
  case System.argv() do
    ["--stdio", python | args] -> {:stdio, {:stdio, python, args}, ["poll", "push"]}
    ["--http", endpoint] -> {:http, {:http, endpoint}, ["poll"]}
    ["--http-sse", endpoint] -> {:http, {:http, endpoint}, ["poll", "push"]}
  end

{:ok, client} = Client.connect(target, timeout: 5_000, probe_timeout: 5_000)

try do
  "2026-07-28" = client.protocol

  {:ok,
   %{
     "_meta" => %{"io.modelcontextprotocol/serverInfo" => %{"name" => "python-events-interop"}},
     "capabilities" => %{"extensions" => %{"io.modelcontextprotocol/events" => %{}}}
   }} = Client.discover(client)

  {:ok,
   %{
     "events" => [
       %{
         "name" => name,
         "delivery" => ^delivery,
         "inputSchema" => schema,
         "payloadSchema" => %{
           "type" => "object",
           "properties" => %{"region" => %{"type" => "string"}},
           "required" => ["region"]
         }
       } = descriptor
     ]
   }} = Client.request(client, "events/list")

  "santé.changed" = name
  region = "Région 1"
  params = %{"name" => name, "arguments" => %{"region" => region}}
  opts = [extension: Events, argument_schema: schema]

  {:ok, %{"events" => [], "cursor" => cursor, "truncated" => false}} =
    Client.request(client, "events/poll", params, opts)

  "before" = cursor

  {:ok,
   %{
     "cursor" => "after",
     "truncated" => false,
     "events" => [
       %{"eventId" => "python-poll-1", "name" => ^name, "data" => %{"region" => ^region}}
     ]
   }} = Client.request(client, "events/poll", Map.put(params, "cursor", cursor), opts)

  report = %{transport: transport, event: name, region: region, cursor: "after"}

  report =
    if "push" in delivery do
      {:ok, subscription} =
        EventsClient.open_push(client, descriptor, %{"region" => region}, cursor: cursor)

      id = subscription.id
      id_key = "io.modelcontextprotocol/subscriptionId"

      %{
        "cursor" => ^cursor,
        "truncated" => false,
        "heartbeatMs" => 30_000,
        "_meta" => %{^id_key => ^id}
      } = subscription.accepted

      {:notification, "notifications/events/event",
       %{
         "name" => ^name,
         "eventId" => event_id,
         "cursor" => "after",
         "data" => %{"region" => ^region},
         "_meta" => %{^id_key => ^id}
       }} = Subscription.next(subscription, 5_000)

      "python-push-1" = event_id

      {:ok, %{"cursor" => "after", "events" => []}} =
        Client.request(client, "events/poll", Map.put(params, "cursor", "after"), opts)

      {:closed, :complete} = Subscription.next(subscription, 5_000)

      {:ok, live_subscription} =
        EventsClient.open_push(client, descriptor, %{"region" => region}, cursor: "after")

      live_id = live_subscription.id
      %{"cursor" => "after", "_meta" => %{^id_key => ^live_id}} = live_subscription.accepted

      :ok = Subscription.close(live_subscription)
      {:ok, %{"requestId" => ^live_id}} = Client.request(client, "fixture/push-cancelled")

      Map.put(report, :push, %{
        event_id: event_id,
        cursor: "after",
        complete: true,
        cancelled: true
      })
    else
      report
    end

  IO.puts(JSON.encode!(report))
after
  Client.close(client)
end
