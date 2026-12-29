project = Path.expand("../..", __DIR__)

core_ebin = System.get_env("SNODO_EBIN") || Path.join(project, "_build/dev/lib/snodo/ebin")

events_ebin =
  System.get_env("SNODO_EVENTS_EBIN") ||
    Path.join(project, "extensions/events/_build/dev/lib/snodo_events/ebin")

for ebin <- [core_ebin, events_ebin] do
  unless File.dir?(ebin),
    do: raise("no compiled code at #{ebin}; see interop/official_client/README.md")

  Code.prepend_path(ebin)
end

{:ok, _apps} = Application.ensure_all_started(:snodo)

alias Snodo.Client
alias Snodo.Client.Subscription
alias Snodo.Extensions.Events
alias Snodo.Extensions.Events.Client, as: EventsClient

check_delivery = fn client, transport ->
  {:ok, %{"events" => descriptors}} = Client.request(client, "events/list")
  push_name = "régional.changed"

  ["live.changed", ^push_name, "santé.changed"] =
    descriptors |> Enum.map(&Map.fetch!(&1, "name")) |> Enum.sort()

  {[%{"delivery" => ["poll"], "inputSchema" => live_schema}], replay_descriptors} =
    Enum.split_with(descriptors, &(&1["name"] == "live.changed"))

  poll =
    for descriptor <- replay_descriptors do
      %{"name" => name, "inputSchema" => schema, "delivery" => delivery} = descriptor
      true = "poll" in delivery
      params = %{"name" => name, "arguments" => %{"region" => "Région 1"}}

      if transport == :http and name == push_name do
        "Region" = get_in(schema, ["properties", "region", "x-mcp-header"])

        {:error, %{__struct__: Snodo.Error, code: -32_020}} =
          Client.request(client, "events/poll", params, extension: Events)
      end

      options = [extension: Events, argument_schema: schema]

      {:ok, %{"events" => [], "cursor" => "before"}} =
        Client.request(client, "events/poll", params, options)

      {:ok, %{"cursor" => "after", "events" => [event]}} =
        Client.request(client, "events/poll", Map.put(params, "cursor", "before"), options)

      %{"eventId" => "poll-1", "name" => ^name, "data" => %{"region" => "Région 1"}} = event
      %{event: name, cursor: "after"}
    end

  live_options = [extension: Events, argument_schema: live_schema]

  live_requests =
    for region <- ["Live Région", "Live 東"] do
      params = %{"name" => "live.changed", "arguments" => %{"region" => region}}

      {:ok, %{"cursor" => nil, "events" => [], "truncated" => false}} =
        Client.request(client, "events/poll", params, live_options)

      {region, Map.put(params, "cursor", nil)}
    end

  live_poll =
    for {region, params} <- live_requests do
      {:ok, %{"cursor" => nil, "truncated" => false, "events" => [event]}} =
        Client.request(client, "events/poll", params, live_options)

      event_id = "live:#{region}"

      %{"eventId" => ^event_id, "name" => "live.changed", "data" => %{"region" => ^region}} =
        event

      {:ok, %{"cursor" => nil, "truncated" => false, "events" => []}} =
        Client.request(client, "events/poll", params, live_options)

      %{region: region, cursor: nil, event_id: event_id}
    end

  descriptor = Enum.find(descriptors, &(&1["name"] == push_name))
  ["poll", "push"] = Enum.sort(descriptor["delivery"])

  {first_region, second_region} = {"Snodo Région", "Snodo 東"}

  {:ok, first} =
    EventsClient.open_push(client, descriptor, %{"region" => first_region}, cursor: "before")

  {:ok, second} =
    EventsClient.open_push(client, descriptor, %{"region" => second_region}, cursor: "before")

  try do
    first_id = first.id
    second_id = second.id
    true = first_id != second_id

    for subscription <- [first, second] do
      id = subscription.id

      %{
        "heartbeatMs" => 30_000,
        "cursor" => "before",
        "_meta" => %{"io.modelcontextprotocol/subscriptionId" => ^id}
      } = subscription.accepted
    end

    {:notification, "notifications/events/event",
     %{"eventId" => "poll-1", "cursor" => "after", "data" => %{"region" => ^first_region}}} =
      Subscription.next(first, 5_000)

    :ok = Subscription.close(first)

    {:closed, {:error, %{__struct__: Snodo.Error, kind: :transport}}} =
      Subscription.next(first, 1_000)

    first_cancelled = if transport == :stdio, do: [first_id], else: []
    both_cancelled = if transport == :stdio, do: [first_id, second_id], else: []

    {:ok,
     %{"structuredContent" => %{"released" => [^first_region], "cancelled" => ^first_cancelled}}} =
      Client.call_tool(client, "stream-lifecycle", %{
        "region" => first_region,
        "advance" => second_region
      })

    {:notification, "notifications/events/event",
     %{"eventId" => "poll-1", "cursor" => "after", "data" => %{"region" => ^second_region}}} =
      Subscription.next(second, 5_000)

    {:notification, "notifications/events/event",
     %{"eventId" => "push-2", "cursor" => "advanced", "data" => %{"region" => ^second_region}}} =
      Subscription.next(second, 5_000)

    :ok = Subscription.close(second)

    {:ok,
     %{
       "structuredContent" => %{
         "released" => [^first_region, ^second_region],
         "cancelled" => ^both_cancelled
       }
     }} = Client.call_tool(client, "stream-lifecycle", %{"region" => second_region})
  after
    :ok = Subscription.close(first)
    :ok = Subscription.close(second)
  end

  {:ok, %{"events" => ^descriptors}} = Client.request(client, "events/list")
  push = %{event: descriptor["name"], cursor: "advanced", heartbeat_ms: 30_000, completed: 2}
  %{poll: poll, live_poll: live_poll, push: push}
end

check_reconnect = fn client ->
  {:ok, %{"events" => descriptors}} = Client.request(client, "events/list")

  await_release = fn name, count ->
    {:ok, %{"structuredContent" => %{"released" => ^count}}} =
      Client.call_tool(client, "wait-for-stream-release", %{"name" => name, "count" => count})
  end

  for {name, start_cursor, event_cursor, heartbeat_cursor} <- [
        {"replay.changed", "before", "after-event", "after-heartbeat"},
        {"cursorless.changed", nil, nil, nil}
      ] do
    descriptor = Enum.find(descriptors, &(&1["name"] == name))
    {:ok, first} = EventsClient.open_push(client, descriptor, %{}, cursor: start_cursor)

    cursor =
      try do
        %{"heartbeatMs" => grant} = first.accepted

        {:notification, "notifications/events/event", %{"eventId" => "initial"} = event} =
          Subscription.next(first, 5_000)

        ^event_cursor = event["cursor"]

        {:notification, "notifications/events/heartbeat", %{"cursor" => received_cursor}} =
          Subscription.next(first, 5_000)

        ^heartbeat_cursor = received_cursor
        {:error, :timeout} = Subscription.next(first, 3 * grant)
        received_cursor
      after
        :ok = Subscription.close(first)
      end

    await_release.(name, 1)
    {:ok, reopened} = EventsClient.open_push(client, descriptor, %{}, cursor: cursor)

    try do
      true = first.id != reopened.id

      {:notification, "notifications/events/event", %{"eventId" => "resumed"}} =
        Subscription.next(reopened, 5_000)
    after
      :ok = Subscription.close(reopened)
    end

    await_release.(name, 2)
    %{event: name, cursor: cursor}
  end
end

check_schema_replacement = fn client ->
  name = "retyped.changed"
  id_key = "io.modelcontextprotocol/subscriptionId"

  {:ok, %{"events" => [%{"name" => ^name} = original]}} = Client.request(client, "events/list")
  "string" = get_in(original, ["payloadSchema", "properties", "value", "type"])
  {:ok, first} = EventsClient.open_push(client, original, %{}, cursor: "before")
  first_id = first.id
  error_data = %{"feature" => "payloadSchema", "reason" => "schema_changed"}

  try do
    {:notification, "notifications/events/event",
     %{"eventId" => "old", "cursor" => "old-head", "data" => %{"value" => "one"}}} =
      Subscription.next(first, 5_000)

    {:ok, %{"content" => [%{"type" => "text", "text" => "replaced"}]}} =
      Client.call_tool(client, "replace-event-schema", %{})

    {:notification, "notifications/events/terminated",
     %{
       "error" => %{"code" => -32_026, "data" => ^error_data, "message" => message},
       "_meta" => %{^id_key => ^first_id}
     }} = Subscription.next(first, 5_000)

    {:closed,
     {:error, %{__struct__: Snodo.Error, code: -32_026, data: ^error_data, message: ^message}}} =
      Subscription.next(first, 5_000)
  after
    :ok = Subscription.close(first)
  end

  {:ok, %{"events" => [%{"name" => ^name} = current]}} = Client.request(client, "events/list")
  "number" = get_in(current, ["payloadSchema", "properties", "value", "type"])
  {:ok, reopened} = EventsClient.open_push(client, current, %{}, cursor: nil)

  try do
    reopened_id = reopened.id
    true = reopened_id != first_id
    %{"cursor" => "new-head", "_meta" => %{^id_key => ^reopened_id}} = reopened.accepted

    {:notification, "notifications/events/event",
     %{
       "eventId" => "new",
       "cursor" => "after-replacement",
       "data" => %{"value" => 2},
       "_meta" => %{^id_key => ^reopened_id}
     }} = Subscription.next(reopened, 5_000)
  after
    :ok = Subscription.close(reopened)
  end

  %{event: name, reason: error_data["reason"], cursor: "after-replacement"}
end

check_missing_capability = fn client ->
  {:ok, %{"capabilities" => capabilities}} = Client.discover(client)
  false = Map.has_key?(Map.get(capabilities, "extensions", %{}), Events.id())

  descriptor = %{
    "name" => "counter.changed",
    "description" => "Counter changes",
    "delivery" => ["push"],
    "inputSchema" => %{"type" => "object"},
    "payloadSchema" => %{"type" => "object"}
  }

  {:error,
   %{
     __struct__: Snodo.Error,
     code: -32_601,
     kind: :protocol,
     message: "The server did not advertise Events",
     data: %{"method" => "events/stream", "protocolVersion" => "2026-07-28"}
   }} = EventsClient.open_push(client, descriptor, %{})

  %{push: "unsupported"}
end

{transport, target} =
  case System.argv() do
    ["--stdio", node, fixture] -> {:stdio, {:stdio, node, [fixture, "--serve-stdio"]}}
    ["--http", endpoint] -> {:http, {:http, endpoint}}
    ["--reconnect-http", endpoint] -> {:reconnect_http, {:http, endpoint}}
    ["--schema-http", endpoint] -> {:schema_http, {:http, endpoint}}
    ["--no-events-http", endpoint] -> {:no_events_http, {:http, endpoint}}
  end

{:ok, client} = Client.connect(target, timeout: 5_000, probe_timeout: 5_000)

try do
  "2026-07-28" = client.protocol

  result =
    case transport do
      :reconnect_http -> check_reconnect.(client)
      :schema_http -> check_schema_replacement.(client)
      :no_events_http -> check_missing_capability.(client)
      _transport -> check_delivery.(client, transport)
    end

  IO.puts(JSON.encode!(result))
after
  Client.close(client)
end
