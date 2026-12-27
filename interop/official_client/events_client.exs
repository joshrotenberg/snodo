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
alias Snodo.Extensions.Events

{transport, target} =
  case System.argv() do
    ["--stdio", node, fixture] -> {:stdio, {:stdio, node, [fixture, "--serve-stdio"]}}
    ["--http", endpoint] -> {:http, {:http, endpoint}}
  end

{:ok, client} = Client.connect(target, timeout: 5_000, probe_timeout: 5_000)

try do
  "2026-07-28" = client.protocol
  {:ok, %{"events" => descriptors}} = Client.request(client, "events/list")

  ["health.changed", "regional.changed"] =
    descriptors |> Enum.map(&Map.fetch!(&1, "name")) |> Enum.sort()

  results =
    for descriptor <- descriptors do
      %{"name" => name, "inputSchema" => schema, "delivery" => ["poll"]} = descriptor
      params = %{"name" => name, "arguments" => %{"region" => "Région 1"}}

      if transport == :http and name == "regional.changed" do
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

  IO.puts(JSON.encode!(results))
after
  Client.close(client)
end
