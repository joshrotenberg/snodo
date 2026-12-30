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

mode = List.first(System.argv())
concurrent_push? = mode in ["--concurrent-push-http", "--concurrent-push-plug"]
executor_options = if concurrent_push?, do: [max_concurrency: 1, max_queue: 0], else: []

if mode in ["--plug", "--concurrent-push-plug"] do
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

  alias Snodo.Error
  alias Snodo.Extensions.Events

  alias Snodo.Extensions.Events.Webhook.{
    Delivery,
    Message,
    SubscriptionKey,
    SubscriptionStore,
    Worker
  }

  alias Snodo.Subscription.Hub
  alias Snodo.Transport.StreamableHTTP.Server

  @behaviour Snodo.Extensions.Events.PushSource

  @webhook_url "https://receiver.example.invalid/events"
  @webhook_principal "events-interop"
  @webhook_region "Région 1"
  @webhook_event "counter.changed"
  @default_webhook_ttl_ms 3_600_000
  @reported_grant_ms 1_500
  @gap_grant_ms 8_000

  defmodule LocalPrincipal do
    @moduledoc false
    @behaviour Snodo.Transport.StreamableHTTP.RequestGate

    @impl true
    def init(opts, _context), do: %{"sub" => Keyword.fetch!(opts, :principal)}

    @impl true
    def check(_request, principal), do: {:ok, principal}
  end

  defmodule CatalogContinue do
    @moduledoc false
    use Snodo.Tool, name: "catalog_continue", description: "Release the post-catalog event"

    @impl true
    def call(_arguments, _context) do
      catalog_added = Agent.get(__MODULE__, & &1)

      case :atomics.compare_exchange(catalog_added, 1, 1, 2) do
        :ok ->
          {:ok, Snodo.Result.text("released")}

        _phase ->
          {:error, Snodo.Error.invalid_params("Catalog event is not ready to release")}
      end
    end
  end

  defmodule CatalogRestore do
    @moduledoc false
    use Snodo.Tool,
      name: "catalog_restore",
      description: "Restore the retired event and notify listeners"

    @impl true
    def call(_arguments, _context) do
      {hub, retired} = Agent.get(__MODULE__, & &1)
      :ok = :atomics.put(retired, 1, 0)
      {:ok, _report} = Hub.publish(hub, Events.list_changed_event())
      {:ok, Snodo.Result.text("restored")}
    end
  end

  defmodule ToolsListChange do
    @moduledoc false
    use Snodo.Tool,
      name: "publish_tools_list_changed",
      description: "Publish a tool-list change on the ordinary listener"

    @impl true
    def call(_arguments, _context) do
      {hub, published} = Agent.get(__MODULE__, & &1)
      {:ok, %{matched: 1}} = Hub.notify_tools_list_changed(hub)
      :ok = :atomics.put(published, 1, 1)
      {:ok, Snodo.Result.text("published")}
    end
  end

  def runtime(hub \\ nil, opts \\ []) do
    # The descriptor starts hidden, becomes visible, then waits for a release before delivery.
    catalog_added = :atomics.new(1, [])
    retired = :atomics.new(1, [])
    {:ok, _control} = Agent.start_link(fn -> catalog_added end, name: CatalogContinue)
    router = Snodo.Router.register_tool(Snodo.Router.new(), CatalogContinue)

    if hub do
      {:ok, _control} = Agent.start_link(fn -> {hub, retired} end, name: CatalogRestore)
      router = Snodo.Router.register_tool(router, CatalogRestore)

      {router, options, publication} =
        add_tools_list_change(router, hub, opts[:tools_list_changed])

      runtime(
        extension(catalog_added, retired, true, publication),
        router,
        Hub.source(hub),
        options
      )
    else
      runtime(extension(catalog_added, retired, false), router, nil)
    end
  end

  defp add_tools_list_change(router, hub, true) do
    published = :atomics.new(1, [])
    {:ok, _control} = Agent.start_link(fn -> {hub, published} end, name: ToolsListChange)

    capabilities = %{
      "tools" => %{"listChanged" => true},
      "extensions" => %{Events.id() => %{"listChanged" => true}}
    }

    {Snodo.Router.register_tool(router, ToolsListChange), [capabilities: capabilities], published}
  end

  defp add_tools_list_change(router, _hub, _enabled), do: {router, [], nil}

  defp runtime(extension, router, subscription_source, options \\ []) do
    Snodo.Server.Runtime.new(
      [
        router: router,
        protocols: [Snodo.Protocol.V2026_07_28],
        server_info: %{"name" => "events-acceptance", "version" => "1"},
        subscription_source: subscription_source,
        extensions: [extension]
      ] ++ options
    )
  end

  defp extension(catalog_added, retired, list_changed, publication \\ nil) do
    {:ok, leases} = Agent.start_link(fn -> %{} end)
    shared_event = occurrence("shared-live", "All regions")

    Snodo.Extensions.Events.extension(
      list_changed: list_changed,
      events: [
        {descriptor("counter.changed"),
         [
           authorize: &authorize/2,
           visible?: &visible?/1,
           push: {__MODULE__, [catalog_added: catalog_added]}
         ]},
        {descriptor("catalog.added"),
         [
           authorize: &authorize/2,
           visible?: fn _context -> :atomics.get(catalog_added, 1) > 0 end,
           poll: &poll/2
         ]},
        {descriptor("cursorless.changed"),
         [authorize: &authorize/2, push: {__MODULE__, [replay: false, publication: publication]}]},
        {descriptor("santé.changed"), [authorize: &authorize/2, poll: &poll/2]},
        {descriptor("live.changed"),
         [authorize: &authorize/2, poll: {:live, &live_poll(&1, &2, leases, shared_event)}]},
        {descriptor("retiring.changed"),
         [
           authorize: &authorize/2,
           visible?: fn _context -> :atomics.get(retired, 1) == 0 end,
           push: {__MODULE__, [retired: retired]}
         ]}
      ]
    )
  end

  def webhook_routes(receiver_port, opts \\ [])
      when receiver_port in 1..65_535 do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    cursorless? = Keyword.get(opts, :cursorless, false)
    retirement_outcome = Keyword.get(opts, :retirement_outcome, :acknowledged)
    reported_grant = :atomics.new(1, [])
    :ok = :atomics.put(reported_grant, 1, Keyword.get(opts, :grant_ms, @reported_grant_ms))
    revoked = :atomics.new(1, [])
    hidden = :atomics.new(1, [])
    clock_shift = :atomics.new(1, [])

    {:ok, store} =
      SubscriptionStore.start_link(clock: fn -> webhook_clock(reported_grant, clock_shift) end)

    {:ok, workers} = DynamicSupervisor.start_link(strategy: :one_for_one)
    starts = :atomics.new(1, [])

    delivery = [
      authorize: fn _key -> :ok end,
      send: fn @webhook_url, attempt ->
        if retirement_outcome == {:retry, :http_5xx},
          do: send_retry_to_receiver(receiver_port, attempt),
          else: send_to_receiver(receiver_port, attempt)
      end
    ]

    extension =
      Snodo.Extensions.Events.extension(
        events: [
          {descriptor(@webhook_event),
           [
             authorize: fn args, context ->
               if :atomics.get(revoked, 1) == 0, do: authorize(args, context), else: :forbidden
             end,
             visible?: fn _context -> :atomics.get(hidden, 1) == 0 end,
             webhook: true
           ]}
        ],
        webhooks: [
          store: store,
          allowlist: [{@webhook_principal, @webhook_url}],
          get_principal: & &1.auth["sub"],
          open: fn record, replay, _context ->
            :atomics.add(starts, 1, 1)

            {:ok, _worker} =
              DynamicSupervisor.start_child(
                workers,
                {Worker,
                 [
                   store: store,
                   record: record,
                   cursor: if(cursorless?, do: nil, else: replay["cursor"]),
                   attempt_timeout_ms: 8_000
                 ] ++ delivery}
              )

            {:ok, false}
          end
        ]
      )

    {:ok, listener} =
      Server.start_link(
        runtime: runtime(extension, Snodo.Router.new(), nil),
        port: 0,
        request_gate: {LocalPrincipal, principal: @webhook_principal}
      )

    IO.puts(JSON.encode!(%{url: Server.url(listener)}))

    {:ok, key} =
      SubscriptionKey.new(@webhook_principal, @webhook_url, @webhook_event, %{
        "region" => @webhook_region
      })

    worker =
      case IO.read(:stdio, :line) do
        "emit\n" ->
          checkpoint = if cursorless?, do: nil, else: "after"
          worker = emit_webhook_event(store, key, checkpoint)
          IO.puts(JSON.encode!(%{webhook_checkpoint: checkpoint}))

          case IO.read(:stdio, :line) do
            "arm-gap\n" ->
              :ok = :atomics.put(reported_grant, 1, @gap_grant_ms)
              serve_webhook_gap(store, key, worker, delivery)

            :eof ->
              :ok
          end

          worker

        "hide-event\n" ->
          hide_webhook_event(store, key, hidden, clock_shift)

        "retire-event\n" ->
          {:ok, record} = SubscriptionStore.get(store, key)
          {:ok, worker} = SubscriptionStore.worker(store, record)
          :ok = SubscriptionStore.set_event_admission(store, @webhook_event, :closed)
          :ok = :atomics.put(hidden, 1, 1)
          {:ok, ^retirement_outcome} = Delivery.retire_event(store, record, delivery)
          :not_found = SubscriptionStore.get(store, key)
          IO.puts(JSON.encode!(%{webhook_terminated: key.id}))
          IO.read(:stdio, :eof)
          worker

        "terminate\n" ->
          :ok = :atomics.put(revoked, 1, 1)
          worker = terminate_webhook(store, key, delivery)
          IO.puts(JSON.encode!(%{webhook_terminated: key.id}))
          IO.read(:stdio, :eof)
          worker

        :eof ->
          nil
      end

    1 = :atomics.get(starts, 1)
    :not_found = SubscriptionStore.get(store, key)
    if is_pid(worker), do: false = Process.alive?(worker)
    :ok = GenServer.stop(listener)
  end

  # Keep real monotonic lease expiry. Control when the SDK schedules refreshes
  # through the advertised wall-clock grant.
  defp webhook_clock(reported_grant, clock_shift) do
    shift = :atomics.get(clock_shift, 1)

    wall_time =
      System.system_time(:millisecond) - @default_webhook_ttl_ms + :atomics.get(reported_grant, 1)

    {System.monotonic_time(:millisecond) + shift, wall_time + shift}
  end

  defp hide_webhook_event(store, key, hidden, clock_shift) do
    {:ok, record} = SubscriptionStore.get(store, key)
    {:ok, worker} = SubscriptionStore.worker(store, record)
    :ok = :atomics.put(hidden, 1, 1)
    IO.puts(JSON.encode!(%{webhook_catalog: "hidden"}))
    IO.read(:stdio, :eof)

    {:ok, ^record} = SubscriptionStore.get(store, key)
    {:ok, ^worker} = SubscriptionStore.worker(store, record)

    # Advance to the original expiry and run the periodic sweep before looking up the lease.
    :ok = :atomics.put(clock_shift, 1, record.deadline - System.monotonic_time(:millisecond) + 1)
    send(store, :sweep)
    :ok = SubscriptionStore.await_worker(worker)
    :not_found = SubscriptionStore.get(store, key)
    worker
  end

  defp emit_webhook_event(store, key, checkpoint) do
    {:ok, record} = SubscriptionStore.get(store, key)
    {:ok, worker} = SubscriptionStore.worker(store, record)
    event = occurrence("webhook-event", @webhook_region) |> Map.put("name", @webhook_event)
    :ok = Worker.enqueue(worker, event)
    :ok = Worker.checkpoint(worker, checkpoint)
    worker
  end

  defp terminate_webhook(store, key, delivery) do
    {:ok, record} = SubscriptionStore.get(store, key)
    {:ok, worker} = SubscriptionStore.worker(store, record)

    body = %{
      "type" => "terminated",
      "error" => %{
        "code" => -32_024,
        "message" => "Event access revoked",
        "data" => %{"reason" => "fixture retired access"}
      }
    }

    {:ok, message} = Message.new(key.id, body)
    :acknowledged = Delivery.attempt(store, record, message, delivery)
    {:ok, _record} = SubscriptionStore.delete_lease(store, record)
    :not_found = SubscriptionStore.get(store, key)
    false = Process.alive?(worker)
    worker
  end

  defp serve_webhook_gap(store, key, worker, delivery) do
    case IO.read(:stdio, :line) do
      "gap\n" ->
        "after" = Worker.cursor(worker)
        {:ok, record} = SubscriptionStore.get(store, key)
        {:ok, message} = Message.new(key.id, %{"type" => "gap", "cursor" => "after-gap"})
        :acknowledged = Delivery.attempt(store, record, message, delivery)
        IO.puts(JSON.encode!(%{webhook_gap: "after-gap"}))

        case IO.read(:stdio, :line) do
          "checkpoint\n" ->
            :ok = Worker.checkpoint(worker, "after-gap")
            IO.puts(JSON.encode!(%{webhook_checkpoint: "after-gap"}))
            IO.read(:stdio, :eof)

          :eof ->
            :ok
        end

      :eof ->
        :ok
    end
  end

  # This fixture adapter routes the fixed approved URL to the test receiver.
  # Only the port comes from the harness, and the destination is loopback.
  defp send_to_receiver(port, %{method: :post, headers: headers, body: body}) do
    url = ~c"http://127.0.0.1:#{port}/events"

    headers =
      for {name, value} <- headers, name != "content-type" do
        {String.to_charlist(name), String.to_charlist(value)}
      end

    options = [autoredirect: false, connect_timeout: 1_000, timeout: 7_000]

    case :httpc.request(:post, {url, headers, ~c"application/json", body}, options, []) do
      {:ok, {{_version, status, _reason}, _headers, _body}} -> {:ok, status}
      {:error, :timeout} -> {:error, :timeout}
      {:error, _reason} -> {:error, :connection_refused}
    end
  end

  # The retry task owns the loopback socket, so no HTTP manager can dispatch
  # a queued request after the task exits.
  defp send_retry_to_receiver(port, %{method: :post, headers: headers, body: body}) do
    options = [:binary, active: false, packet: :http_bin]
    request_headers = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

    request = [
      "POST /events HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n",
      "Content-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\n",
      request_headers,
      "\r\n",
      body
    ]

    with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, options, 1_000) do
      try do
        with :ok <- :gen_tcp.send(socket, request),
             {:ok, {:http_response, _version, status, _reason}} <-
               :gen_tcp.recv(socket, 0, 7_000) do
          {:ok, status}
        end
      after
        :gen_tcp.close(socket)
      end
    end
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

  defp poll(%{"cursor" => "stale"}, _context) do
    {:ok, %{"events" => [], "cursor" => "before", "truncated" => true, "nextPollMs" => 1_000}}
  end

  defp poll(%{"cursor" => "before", "arguments" => %{"region" => region}}, _context) do
    {:ok,
     %{"events" => [occurrence("polled", region)], "cursor" => "after", "nextPollMs" => 30_000}}
  end

  defp poll(%{"cursor" => "empty-start"}, _context) do
    {:ok,
     %{"events" => [], "cursor" => "empty-filtered", "hasMore" => true, "nextPollMs" => 60_000}}
  end

  defp poll(%{"cursor" => "empty-filtered"}, _context) do
    {:ok,
     %{
       "events" => [],
       "cursor" => "empty-reset",
       "truncated" => true,
       "hasMore" => true,
       "nextPollMs" => 60_000
     }}
  end

  defp poll(%{"cursor" => "empty-reset", "arguments" => %{"region" => region}}, _context) do
    {:ok,
     %{
       "events" => [occurrence("after-empty-pages", region)],
       "cursor" => "empty-head",
       "nextPollMs" => 60_000
     }}
  end

  defp poll(%{"cursor" => cursor}, _context) do
    {:ok, %{"events" => [], "cursor" => cursor || "before", "nextPollMs" => 30_000}}
  end

  defp live_poll(
         %{"arguments" => %{"region" => region} = arguments},
         context,
         leases,
         shared_event
       ) do
    key = {context.auth, arguments}

    position =
      Agent.get_and_update(leases, fn positions ->
        position = Map.get(positions, key, 0)
        {position, Map.put(positions, key, position + 1)}
      end)

    {events, more?, interval} =
      case {region, position} do
        {"Dedup region", page} when page in [0, 1] ->
          {[shared_event], true, 60_000}

        {"Dedup region", 2} ->
          {[occurrence("after-duplicate", region)], false, 60_000}

        {"Dedup region", 3} ->
          {[shared_event], false, 60_000}

        {"Dedup region", _position} ->
          {[], false, 60_000}

        {_region, 0} ->
          {[], false, 3_500}

        {_region, 1} ->
          {[occurrence("live-1", region)], true, 60_000}

        {_region, 2} ->
          {[occurrence("live-2", region)], false, 60_000}

        _ ->
          {[], false, 60_000}
      end

    {:ok, %{"events" => events, "cursor" => nil, "hasMore" => more?, "nextPollMs" => interval}}
  end

  @impl true
  def open(
        %{"arguments" => %{"region" => region}, "cursor" => nil},
        context,
        replay: false,
        publication: publication
      )
      when region == "Idle cursorless region" or
             (region == "Push routing region" and is_reference(publication)) do
    publication = if region == "Push routing region", do: publication

    handle = %{
      id: context.request_id,
      region: region,
      idle_cursorless?: true,
      publication: publication,
      pulls: :atomics.new(2, [])
    }

    {:ok, %{"cursor" => nil, "truncated" => false}, handle}
  end

  def open(%{"arguments" => %{"region" => region}}, context, replay: false, publication: _flag) do
    {:ok, %{"cursor" => nil, "truncated" => true},
     %{id: context.request_id, region: region, replay?: false, pulls: :atomics.new(1, [])}}
  end

  def open(%{"arguments" => %{"region" => "Silent region"}, "cursor" => cursor}, context, _opts) do
    handle = %{id: context.request_id, silent_cursor: cursor, pulls: :atomics.new(1, [])}
    {:ok, %{"cursor" => cursor, "truncated" => false}, handle}
  end

  def open(%{"arguments" => %{"region" => region}, "cursor" => cursor}, context, opts) do
    live? = is_nil(cursor)

    # A live subscription starts at the checkpoint reached by the replay stream.
    {position, truncated?} =
      if cursor == "stale", do: {"before", true}, else: {cursor || "caught-up", false}

    handle = %{
      id: context.request_id,
      region: region,
      live?: live?,
      retired: Keyword.get(opts, :retired),
      catalog_added: Keyword.get(opts, :catalog_added),
      checkpoint: if(live?, do: "after-resume", else: "caught-up"),
      pulls: :atomics.new(1, [])
    }

    {:ok, %{"cursor" => position, "truncated" => truncated?}, handle}
  end

  @impl true
  def next(%{retired: retired}, _opts) when not is_nil(retired) do
    :ok = :atomics.put(retired, 1, 1)

    {:terminated,
     %Error{
       code: -32_023,
       message: "Event type removed",
       kind: :extension,
       data: %{"kind" => "event"}
     }}
  end

  def next(%{idle_cursorless?: true} = handle, _opts) do
    case :atomics.add_get(handle.pulls, 1, 1) do
      1 ->
        {:event, occurrence("live:#{handle.id}", handle.region)}

      _position ->
        if handle.publication && :atomics.get(handle.publication, 1) == 1 &&
             :atomics.exchange(handle.pulls, 2, 1) == 0 do
          {:event, occurrence("after-tools-change:#{handle.id}", handle.region)}
        else
          idle_position(nil)
        end
    end
  end

  def next(%{replay?: false} = handle, _opts) do
    case :atomics.add_get(handle.pulls, 1, 1) do
      1 -> {:event, occurrence("live-before-gap", handle.region)}
      2 -> {:gap, nil}
      3 -> {:event, occurrence("live-after-gap", handle.region)}
      4 -> {:position, nil}
      _ -> idle_position(nil)
    end
  end

  def next(%{silent_cursor: cursor} = handle, _opts) do
    case {cursor, :atomics.add_get(handle.pulls, 1, 1)} do
      {"before", 1} ->
        {:event,
         occurrence("before-silence", "Silent region") |> Map.put("cursor", "after-event")}

      {"before", _position} ->
        idle_position("after-heartbeat")

      {"after-heartbeat", 1} ->
        {:event,
         occurrence("after-silence", "Silent region") |> Map.put("cursor", "after-resume")}

      {"after-heartbeat", _position} ->
        idle_position("after-resume")

      {_cursor, _position} ->
        idle_position(cursor)
    end
  end

  def next(handle, _opts) do
    case {:atomics.add_get(handle.pulls, 1, 1), handle.live?} do
      {1, _live?} ->
        {:error, Error.internal("Temporary upstream failure")}

      {2, true} ->
        {:event, occurrence("live", handle.region) |> Map.put("cursor", "live-after")}

      {2, false} ->
        {:event, occurrence("pushed", handle.region) |> Map.put("cursor", "after")}

      {3, true} ->
        {:gap, "after-gap"}

      {4, true} ->
        _phase = :atomics.compare_exchange(handle.catalog_added, 1, 0, 1)
        {:event, occurrence("resumed", handle.region) |> Map.put("cursor", handle.checkpoint)}

      {3, false} ->
        {:position, handle.checkpoint}

      {5, true} ->
        {:position, handle.checkpoint}

      {_position, true} ->
        case :atomics.compare_exchange(handle.catalog_added, 1, 2, 3) do
          :ok ->
            {:event,
             occurrence("catalog-continued", handle.region) |> Map.put("cursor", "after-catalog")}

          3 ->
            idle_position("after-catalog")

          _phase ->
            idle_position(handle.checkpoint)
        end

      {_position, false} ->
        idle_position(handle.checkpoint)
    end
  end

  # Keep writing so Plug can detect an aborted response after delivery.
  defp idle_position(cursor) do
    receive do
    after
      250 -> {:position, cursor}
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

case System.argv() do
  ["--webhook"] ->
    IO.puts(JSON.encode!(EventsFixture.webhook_messages()))

  ["--webhook-routes", port] ->
    :ok = EventsFixture.webhook_routes(String.to_integer(port))

  ["--webhook-termination", port] ->
    :ok = EventsFixture.webhook_routes(String.to_integer(port), grant_ms: 8_000)

  ["--webhook-retirement-retry", port] ->
    :ok =
      EventsFixture.webhook_routes(String.to_integer(port),
        grant_ms: 60_000,
        retirement_outcome: {:retry, :http_5xx}
      )

  ["--webhook-cursorless", port] ->
    :ok = EventsFixture.webhook_routes(String.to_integer(port), cursorless: true, grant_ms: 3_000)

  ["--stdio"] ->
    :ok = Snodo.Transport.Stdio.serve(EventsFixture.runtime(), max_subscriptions: 1)

  [mode] when mode in ["--http", "--silent-push-http", "--concurrent-push-http"] ->
    max_subscriptions =
      case mode do
        "--concurrent-push-http" -> 4
        "--silent-push-http" -> 2
        "--http" -> 1
      end

    runtime =
      if concurrent_push? do
        {:ok, hub} = Snodo.Subscription.Hub.start_link()
        EventsFixture.runtime(hub, tools_list_changed: true)
      else
        EventsFixture.runtime()
      end

    options = [runtime: runtime, port: 0, max_subscriptions: max_subscriptions]

    {:ok, listener} =
      Snodo.Transport.StreamableHTTP.Server.start_link(options ++ executor_options)

    IO.puts(JSON.encode!(%{url: Snodo.Transport.StreamableHTTP.Server.url(listener)}))
    IO.read(:stdio, :eof)
    :ok = GenServer.stop(listener)

  [mode] when mode in ["--plug", "--concurrent-push-plug"] ->
    {:ok, executor} = Snodo.Server.Executor.start_link(executor_options)
    {:ok, hub} = Snodo.Subscription.Hub.start_link()
    max_subscriptions = if concurrent_push?, do: 4, else: 1

    {:ok, listener} =
      Bandit.start_link(
        plug:
          {Snodo.Transport.Plug,
           runtime: EventsFixture.runtime(hub, tools_list_changed: concurrent_push?),
           executor: executor,
           disconnect_probe_ms: 10,
           subscription_keepalive_ms: 50,
           max_subscriptions: max_subscriptions},
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    IO.puts(JSON.encode!(%{url: "http://127.0.0.1:#{port}/mcp"}))
    IO.read(:stdio, :eof)
    :ok = Supervisor.stop(listener)
end
