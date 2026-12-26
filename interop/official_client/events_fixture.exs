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

if System.argv() == ["--plug"] do
  build =
    System.get_env("SNODO_PLUG_BUILD") ||
      Path.join(project, "integrations/plug/_build/dev/lib")

  ebins = Path.wildcard(Path.join(build, "*/ebin"))

  unless ebins != [],
    do: raise("no Plug build at #{build}; see interop/official_client/README.md")

  for ebin <- ebins, Path.basename(Path.dirname(ebin)) != "snodo", do: Code.prepend_path(ebin)
  {:ok, _apps} = Application.ensure_all_started(:bandit)
end

{:ok, _apps} = Application.ensure_all_started(:snodo_events)

defmodule EventsFixture do
  @moduledoc false

  alias Snodo.Extensions.Events.Webhook.Message

  @behaviour Snodo.Extensions.Events.PushSource

  def extension do
    Snodo.Extensions.Events.extension(
      events: [
        {descriptor("counter.changed"),
         [authorize: &authorize/2, visible?: &visible?/1, push: {__MODULE__, []}]},
        {descriptor("health.changed"), [authorize: &authorize/2, poll: &poll/2]}
      ]
    )
  end

  def webhook_messages do
    subscription_id = "sub_fixture"
    current = "whsec_" <> Base.encode64(:binary.copy(<<12>>, 32))
    previous = "whsec_" <> Base.encode64(:binary.copy(<<19>>, 32))
    timestamp = System.system_time(:second)

    messages =
      for {type, body} <- [
            {"event",
             occurrence("webhook-event", "Région 1") |> Map.put("name", "counter.changed")},
            {"verification", %{"type" => "verification", "challenge" => "fixture-nonce"}},
            {"gap", %{"type" => "gap", "cursor" => "new-position"}},
            {"terminated",
             %{
               "type" => "terminated",
               "error" => %{"code" => -32_024, "message" => "Access revoked"}
             }}
          ],
          into: %{} do
        {:ok, message} = Message.new(subscription_id, body)
        {type, message}
      end

    attempts =
      Map.new(messages, fn {type, message} ->
        {type, sign(message, current, previous, timestamp)}
      end)

    %{
      subscription_id: subscription_id,
      current: current,
      previous: previous,
      attempts:
        Map.put(attempts, "retry", sign(messages["event"], current, previous, timestamp + 1))
    }
  end

  defp sign(message, current, previous, timestamp) do
    {:ok, attempt} =
      Message.sign(message, current,
        previous_secret: previous,
        timestamp: timestamp
      )

    %{
      method: Atom.to_string(attempt.method) |> String.upcase(),
      headers: Map.new(attempt.headers),
      body: attempt.body
    }
  end

  defp descriptor(name) do
    %{
      "name" => name,
      "inputSchema" => %{
        "type" => "object",
        "required" => ["region"],
        "properties" => %{"region" => %{"type" => "string", "x-mcp-header" => "Region"}}
      },
      "payloadSchema" => %{
        "type" => "object",
        "required" => ["region"],
        "properties" => %{"region" => %{"type" => "string"}}
      }
    }
  end

  defp authorize(%{"region" => "denied"}, _context), do: :forbidden
  defp authorize(_arguments, _context), do: :ok

  # The delayed admission exercises Plug's disconnect probe without committing
  # the SSE response before the header and authorization checks finish.
  defp visible?(%{request_method: "events/stream"}) do
    receive do
    after
      40 -> true
    end
  end

  defp visible?(_context), do: true

  defp poll(%{"cursor" => "before", "arguments" => %{"region" => region}}, _context) do
    {:ok,
     %{"events" => [occurrence("polled", region)], "cursor" => "after", "nextPollMs" => 30_000}}
  end

  defp poll(%{"cursor" => cursor}, _context) do
    {:ok, %{"events" => [], "cursor" => cursor || "before", "nextPollMs" => 30_000}}
  end

  @impl true
  def open(%{"arguments" => %{"region" => region}, "cursor" => cursor}, context, _opts) do
    {position, truncated?} = if cursor == "stale", do: {"before", true}, else: {cursor, false}
    handle = %{id: context.request_id, region: region, pulls: :atomics.new(1, [])}
    {:ok, %{"cursor" => position, "truncated" => truncated?}, handle}
  end

  @impl true
  def next(handle, _opts) do
    case :atomics.add_get(handle.pulls, 1, 1) do
      1 ->
        {:event, occurrence("pushed", handle.region) |> Map.put("cursor", "after")}

      2 ->
        {:position, "caught-up"}

      position ->
        # A quiet upstream can still advance its watermark. Keep advancing the
        # fixture so Plug can detect an aborted response on its next write.
        receive do
        after
          250 -> {:position, "watermark-#{position}"}
        end
    end
  end

  @impl true
  def close(handle, reason, _opts) do
    detail = %{"id" => handle.id, "reason" => close_reason(reason)}
    relay = self()

    # Wait for source cleanup and slot release before allowing a replacement.
    spawn(fn ->
      monitor = Process.monitor(relay)

      receive do
        {:DOWN, ^monitor, :process, ^relay, _reason} ->
          IO.puts(:stderr, "events fixture closed " <> JSON.encode!(detail))
      end
    end)

    :ok
  end

  defp close_reason({:cancelled, _reason}), do: "cancelled"
  defp close_reason(:disconnected), do: "disconnected"
  defp close_reason({:disconnected, _reason}), do: "disconnected"
  defp close_reason(reason), do: inspect(reason)

  defp occurrence(id, region) do
    %{
      "eventId" => id,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "data" => %{"region" => region}
    }
  end
end

runtime =
  Snodo.Server.Runtime.new(
    router: Snodo.Router.new(),
    protocols: [Snodo.Protocol.V2026_07_28],
    server_info: %{"name" => "events-acceptance", "version" => "1"},
    extensions: [EventsFixture.extension()]
  )

case System.argv() do
  ["--webhook"] ->
    IO.puts(JSON.encode!(EventsFixture.webhook_messages()))

  ["--stdio"] ->
    :ok = Snodo.Transport.Stdio.serve(runtime, max_subscriptions: 1)

  ["--http"] ->
    {:ok, listener} =
      Snodo.Transport.StreamableHTTP.Server.start_link(
        runtime: runtime,
        port: 0,
        max_subscriptions: 1
      )

    IO.puts(JSON.encode!(%{url: Snodo.Transport.StreamableHTTP.Server.url(listener)}))
    IO.read(:stdio, :eof)
    :ok = GenServer.stop(listener)

  ["--plug"] ->
    {:ok, executor} = Snodo.Server.Executor.start_link()

    {:ok, listener} =
      Bandit.start_link(
        plug:
          {Snodo.Transport.Plug,
           runtime: runtime, executor: executor, disconnect_probe_ms: 10, max_subscriptions: 1},
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    IO.puts(JSON.encode!(%{url: "http://127.0.0.1:#{port}/mcp"}))
    IO.read(:stdio, :eof)
    :ok = Supervisor.stop(listener)
end
