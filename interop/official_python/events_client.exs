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
alias Snodo.Extensions.Events

{transport, target} =
  case System.argv() do
    ["--stdio", python | args] -> {:stdio, {:stdio, python, args}}
    ["--http", endpoint] -> {:http, {:http, endpoint}}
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
         "delivery" => ["poll"],
         "inputSchema" => schema,
         "payloadSchema" => %{
           "type" => "object",
           "properties" => %{"region" => %{"type" => "string"}},
           "required" => ["region"]
         }
       }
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

  IO.puts(JSON.encode!(%{transport: transport, event: name, region: region, cursor: "after"}))
after
  Client.close(client)
end
