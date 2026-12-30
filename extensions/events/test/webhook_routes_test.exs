defmodule Snodo.Extensions.Events.WebhookRoutesTest do
  use ExUnit.Case, async: true

  alias Snodo.{Client, Context, Error, Router, Server}
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.Client, as: EventsClient

  alias Snodo.Extensions.Events.Webhook.{
    Admission,
    Delivery,
    Message,
    RouteOutcome,
    Routes,
    SubscriptionKey,
    SubscriptionStore,
    Worker
  }

  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Transport.Context, as: TransportContext
  alias Snodo.Transport.StreamableHTTP

  @name "counter.changed"
  @url "https://receiver.example/hooks"
  @region %{"region" => "west"}
  @subscribe "events/subscribe"
  @unsubscribe "events/unsubscribe"

  defmodule DslCallbacks do
    def get_principal(context), do: context.auth["sub"]
    def authorize(_arguments, _context), do: :ok
    def open(_record, _replay, _context), do: {:error, Error.internal("Source offline")}
  end

  defmodule DslServer do
    use Snodo.Server,
      name: "events-webhook-dsl",
      version: "1",
      extensions: [
        Events.extension(
          events: [
            {%{
               "name" => "ready",
               "inputSchema" => %{"type" => "object"},
               "payloadSchema" => %{"type" => "object"}
             }, [authorize: &DslCallbacks.authorize/2, webhook: true]}
          ],
          webhooks: [
            store: __MODULE__,
            get_principal: &DslCallbacks.get_principal/1,
            open: &DslCallbacks.open/3
          ]
        )
      ]
  end

  test "installs webhook configuration through the server DSL" do
    assert %{"result" => %{"events" => [%{"name" => "ready", "delivery" => ["webhook"]}]}} =
             dispatch(DslServer.runtime(), "events/list")
  end

  setup do
    store = start_supervised!(SubscriptionStore)
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    %{store: store, supervisor: supervisor}
  end

  test "advertises webhook, opens once, and refreshes from the worker's safe cursor", fixture do
    runtime = runtime(fixture)

    assert %{"result" => %{"events" => [%{"name" => @name, "delivery" => ["webhook"]}]}} =
             dispatch(runtime, "events/list")

    params = Map.merge(subscribe(), %{"cursor" => "old", "maxAgeMs" => 42})

    assert %{
             "result" => %{
               "resultType" => "complete",
               "id" => id,
               "cursor" => "source-start",
               "truncated" => true,
               "refreshBefore" => expires
             }
           } =
             dispatch(runtime, @subscribe, params)

    assert {:ok, _timestamp, 0} = DateTime.from_iso8601(expires)
    assert_receive {:opened, worker, %{"cursor" => "old", "maxAgeMs" => 42}}

    assert :ok = Worker.enqueue(worker, occurrence())
    assert :ok = Worker.checkpoint(worker, "after")
    assert_receive {:sent, %{"cursor" => "source-start", "eventId" => "counter-1"}}
    assert_receive {:snodo_webhook_delivery, ^worker, :acknowledged}

    assert %{"result" => %{"id" => ^id, "cursor" => "after", "truncated" => false}} =
             dispatch(runtime, @subscribe, params)

    refute_received {:opened, _, _}

    assert %{"error" => %{"code" => -32_023}} =
             dispatch(runtime, @unsubscribe, unsubscribe(), "bob")

    assert Process.alive?(worker)
    assert %{"result" => result} = dispatch(runtime, @unsubscribe, unsubscribe())
    assert Map.drop(result, ["_meta"]) == %{}
    refute Process.alive?(worker)
  end

  test "a client subscribes, refreshes, and unsubscribes with HTTP routing mirrors", fixture do
    runtime = runtime(fixture, get_principal: fn _context -> "alice" end)
    listener = start_supervised!({StreamableHTTP.Server, runtime: runtime, port: 0})
    url = StreamableHTTP.Server.url(listener)
    assert {:ok, client} = Client.connect({:http, url}, protocol: "2026-07-28")

    try do
      assert {:ok, %{"events" => [%{"inputSchema" => schema}]}} =
               Client.request(client, "events/list")

      assert {:error, %Error{code: -32_020}} =
               EventsClient.subscribe_webhook(client, subscribe())

      opts = [argument_schema: schema]

      assert {:ok, %{"id" => id, "cursor" => "source-start"}} =
               EventsClient.subscribe_webhook(client, subscribe(), opts)

      assert_receive {:opened, worker, _replay}

      assert {:ok, %{"id" => ^id}} = EventsClient.subscribe_webhook(client, subscribe(), opts)
      refute_received {:opened, _worker, _replay}

      assert {:ok, _} = EventsClient.unsubscribe_webhook(client, unsubscribe(), opts)
      refute Process.alive?(worker)
    after
      Client.close(client)
    end
  end

  test "refresh reports the current delivery failure streak and clears it after success",
       fixture do
    observer = self()

    sender = fn @url, request ->
      %{"eventId" => id} = JSON.decode!(request.body)
      send(observer, {:status_attempt, id, self()})

      receive do
        {:outcome, outcome} -> outcome
      end
    end

    runtime = runtime(fixture, open: opener(fixture, observer, sender))

    assert %{"result" => %{"id" => id} = initial} = dispatch(runtime, @subscribe, subscribe())
    refute Map.has_key?(initial, "deliveryStatus")
    assert_receive {:opened, worker, _replay}

    assert %{
             "active" => true,
             "lastDeliveryAt" => nil,
             "lastError" => nil
           } = delivery_status(runtime)

    assert :ok = Worker.enqueue(worker, occurrence())
    assert_receive {:status_attempt, "counter-1", first}
    send(first, {:outcome, {:ok, 410}})
    assert_receive {:snodo_webhook_delivery, ^worker, {:abandoned, :gone}}

    assert %{
             "active" => true,
             "lastDeliveryAt" => nil,
             "lastError" => "http_4xx",
             "failedSince" => failed_since
           } = delivery_status(runtime)

    assert {:ok, _time, 0} = DateTime.from_iso8601(failed_since)
    assert :ok = Worker.enqueue(worker, %{occurrence() | "eventId" => "second"})
    assert_receive {:status_attempt, "second", second}
    send(second, {:outcome, {:ok, 413}})
    assert_receive {:snodo_webhook_delivery, ^worker, {:abandoned, :payload_too_large}}

    assert %{"lastError" => "http_4xx", "failedSince" => ^failed_since} =
             delivery_status(runtime)

    assert :ok = Worker.enqueue(worker, %{occurrence() | "eventId" => "third"})
    assert_receive {:status_attempt, "third", third}
    send(third, {:outcome, {:ok, 204}})
    assert_receive {:snodo_webhook_delivery, ^worker, :acknowledged}

    assert %{"result" => %{"id" => ^id, "deliveryStatus" => status}} =
             dispatch(runtime, @subscribe, subscribe())

    assert %{"active" => true, "lastDeliveryAt" => delivered_at, "lastError" => nil} = status
    assert {:ok, _time, 0} = DateTime.from_iso8601(delivered_at)
    refute Map.has_key?(status, "failedSince")
  end

  test "legacy Events installations leave webhook methods and advertising disabled", fixture do
    runtime = runtime(fixture, webhooks: nil, events: [event(poll: &empty_poll/2, webhook: true)])

    assert %{"result" => %{"events" => [%{"delivery" => ["poll"]}]}} =
             dispatch(runtime, "events/list")

    assert %{"error" => %{"code" => -32_601}} = dispatch(runtime, @subscribe, subscribe())
    assert %{"error" => %{"code" => -32_601}} = dispatch(runtime, @unsubscribe, unsubscribe())
  end

  test "rejects unauthorized, hidden and non-webhook subscriptions before opening", fixture do
    runtime = runtime(fixture)
    assert %{"error" => %{"code" => -32_024}} = dispatch(runtime, @subscribe, subscribe(), nil)

    assert %{"error" => %{"code" => -32_027}} =
             dispatch(
               runtime,
               @subscribe,
               put_in(subscribe(), ["delivery", "url"], @url <> "/unapproved")
             )

    hidden = runtime(fixture, events: [event(webhook: true, visible?: fn _ -> false end)])
    assert %{"error" => %{"code" => -32_023}} = dispatch(hidden, @subscribe, subscribe())

    poll = runtime(fixture, events: [event(poll: &empty_poll/2)])

    assert %{
             "error" => %{
               "code" => -32_026,
               "data" => %{"feature" => "deliveryMode", "value" => "webhook"}
             }
           } =
             dispatch(poll, @subscribe, subscribe())

    refute_received {:opened, _, _}
  end

  test "HTTP validates event-name and subscription argument headers on both routes", fixture do
    runtime = runtime(fixture)
    name = {"mcp-name", @name}
    region = {"mcp-param-region", "west"}

    for headers <- [
          [],
          [{"mcp-name", "wrong"}, region],
          [name],
          [name, {"mcp-param-region", "east"}]
        ] do
      assert %StreamableHTTP.Response{status: 400, body: body} =
               http(runtime, @subscribe, subscribe(), headers)

      assert %{"error" => %{"code" => -32_020}} = JSON.decode!(body)
    end

    assert %StreamableHTTP.Response{status: 200, body: body} =
             http(runtime, @subscribe, subscribe(), [name, region])

    assert %{"result" => %{"cursor" => "source-start"}} = JSON.decode!(body)
    assert_receive {:opened, worker, _replay}

    assert %StreamableHTTP.Response{status: 400, body: body} =
             http(runtime, @unsubscribe, unsubscribe(), [name])

    assert %{"error" => %{"code" => -32_020}} = JSON.decode!(body)
    assert Process.alive?(worker)

    assert %StreamableHTTP.Response{status: 200, body: body} =
             http(runtime, @unsubscribe, unsubscribe(), [name, region])

    assert %{"result" => result} = JSON.decode!(body)
    assert Map.drop(result, ["_meta"]) == %{}
    refute Process.alive?(worker)
  end

  test "a hidden event still requires its argument mirrors for owner cleanup", fixture do
    assert %{"result" => %{}} = dispatch(runtime(fixture), @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}

    hidden = runtime(fixture, events: [event(webhook: true, visible?: fn _ -> false end)])
    name = {"mcp-name", @name}

    assert %StreamableHTTP.Response{status: 400, body: body} =
             http(hidden, @unsubscribe, unsubscribe(), [name])

    assert %{"error" => %{"code" => -32_020}} = JSON.decode!(body)
    assert Process.alive?(worker)

    assert %StreamableHTTP.Response{status: 200, body: body} =
             http(hidden, @unsubscribe, unsubscribe(), [name, {"mcp-param-region", "west"}])

    assert %{"result" => %{}} = JSON.decode!(body)
    refute Process.alive?(worker)
  end

  test "a webhook source without replay grants a null cursor without truncation", fixture do
    open = opener(fixture, self(), fn @url, _request -> {:ok, 204} end, nil)
    runtime = runtime(fixture, open: open)
    params = Map.put(subscribe(), "cursor", "old")

    assert %{"result" => %{"id" => id, "cursor" => nil, "truncated" => false}} =
             dispatch(runtime, @subscribe, params)

    assert_receive {:opened, _worker, %{"cursor" => "old"}}

    assert %{"result" => %{"id" => ^id, "cursor" => nil, "truncated" => false}} =
             dispatch(runtime, @subscribe, params)

    assert %{"result" => %{}} = dispatch(runtime, @unsubscribe, unsubscribe())
  end

  test "failed source activation removes the lease", fixture do
    broken = fn _record, _replay, _context -> {:error, Error.internal("Upstream unavailable")} end
    runtime = runtime(fixture, open: broken)

    assert %{"error" => %{"code" => -32_603, "message" => "Upstream unavailable"}} =
             dispatch(runtime, @subscribe, subscribe())

    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert :not_found = SubscriptionStore.get(fixture.store, key)
    assert %{"error" => %{"code" => -32_023}} = dispatch(runtime, @unsubscribe, unsubscribe())
  end

  test "an opener that throws after attaching a worker rolls back both", fixture do
    observer = self()
    start_source = opener(fixture, observer)

    broken = fn record, replay, context ->
      start_source.(record, replay, context)
      assert {:ok, worker} = SubscriptionStore.worker(fixture.store, record)
      assert :ok = Worker.enqueue(worker, occurrence())
      send(observer, {:awaiting_failure, self()})

      receive do
        :fail_open -> throw(:startup_failed)
      end
    end

    runtime = runtime(fixture, open: broken)
    request = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    assert_receive {:opened, worker, _replay}
    assert_receive {:awaiting_failure, opener}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    secret = subscribe()["delivery"]["secret"]
    assert {:error, :routed_lease} = SubscriptionStore.put_verified(fixture.store, key, secret)
    refute_receive {:sent, _body}, 100
    send(opener, :fail_open)

    assert %{
             "error" => %{
               "code" => -32_603,
               "message" => "Could not activate Events webhook source"
             }
           } = Task.await(request)

    refute Process.alive?(worker)
    refute_received {:sent, _body}
    assert :not_found = SubscriptionStore.get(fixture.store, key)
  end

  test "a failed worker rebuild preserves the granted deadline and signing secret", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{"id" => id}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    owner = self()
    start_source = opener(fixture, owner)

    broken = fn record, replay, context ->
      start_source.(record, replay, context)
      send(owner, {:failed_reservation, record})
      {:error, Error.internal("Source offline")}
    end

    params =
      subscribe()
      |> put_in(["delivery", "secret"], "whsec_" <> Base.encode64(:binary.copy(<<5>>, 32)))
      |> Map.put("ttlMs", 60_000)

    assert %{"error" => %{"code" => -32_603, "message" => "Source offline"}} =
             dispatch(runtime(fixture, open: broken), @subscribe, params)

    assert_receive {:opened, failed_worker, _}
    assert_receive {:failed_reservation, failed}
    refute Process.alive?(failed_worker)
    assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)

    assert %{"result" => %{"id" => ^id}} = dispatch(runtime, @subscribe, params)
    assert_receive {:opened, replacement, _}
    assert {:ok, renewed} = SubscriptionStore.get(fixture.store, key)
    assert renewed.secret == params["delivery"]["secret"]
    assert {old_secret, _expires} = renewed.previous_secret
    assert old_secret == original.secret
    refute renewed.lease == failed.lease
    assert :not_found = SubscriptionStore.worker(fixture.store, failed)
    assert {:ok, ^replacement} = SubscriptionStore.worker(fixture.store, renewed)
  end

  test "terminating a request during a worker rebuild preserves the prior grant", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    start_source = opener(fixture, self())

    pending = fn record, replay, context ->
      result = start_source.(record, replay, context)

      receive do
        :finish_open -> result
      end
    end

    {request, request_monitor} =
      spawn_monitor(fn -> dispatch(runtime(fixture, open: pending), @subscribe, subscribe()) end)

    assert_receive {:opened, rebuilding, _}
    worker_monitor = Process.monitor(rebuilding)
    Process.exit(request, :kill)
    assert_receive {:DOWN, ^request_monitor, :process, ^request, :killed}
    assert_receive {:DOWN, ^worker_monitor, :process, ^rebuilding, :normal}
    assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)
    assert %{"result" => %{}} = dispatch(runtime, @unsubscribe, unsubscribe())
  end

  test "unsubscribe waits for a replacement worker that is still shutting down", fixture do
    store = start_supervised!({SubscriptionStore, limit: 1}, id: :limited_store)
    fixture = %{fixture | store: store}
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    {rebuilding, worker_monitor} = suspend_abandoned_replacement(fixture)

    try do
      assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)

      assert %{
               "error" => %{
                 "code" => -32_603,
                 "message" => "Events webhook activation unavailable"
               }
             } = dispatch(runtime, @subscribe, subscribe())

      refute_received {:opened, _, _}

      assert %{
               "error" => %{
                 "code" => -32_603,
                 "message" => "Events webhook worker shutdown could not be confirmed"
               }
             } = dispatch(runtime, @unsubscribe, unsubscribe())

      assert :not_found = SubscriptionStore.get(store, key)
      assert Process.alive?(rebuilding)

      assert {:error, :activation_pending} =
               SubscriptionStore.reserve(store, key, subscribe()["delivery"]["secret"], nil)

      assert {:ok, other} = SubscriptionKey.new("bob", @url, @name, @region)

      assert {:error, :subscription_limit} =
               SubscriptionStore.reserve(store, other, subscribe()["delivery"]["secret"], nil)
    after
      :ok = :sys.resume(rebuilding)
    end

    assert_receive {:DOWN, ^worker_monitor, :process, ^rebuilding, :normal}
  end

  test "admission reports the abandoned replacement for local source cleanup", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)
    {rebuilding, worker_monitor} = suspend_abandoned_replacement(fixture)

    admission =
      Admission.new!(fixture.store,
        get_principal: fn context -> context.auth["sub"] end,
        authorize: fn _name, _arguments, _context -> :ok end
      )

    context = %Context{
      protocol: V2026_07_28,
      protocol_version: "2026-07-28",
      transport: %TransportContext{},
      auth: %{"sub" => "alice"}
    }

    try do
      assert {:error, %Error{cause: {:worker_shutdown_timeout, ^original, ^rebuilding}}} =
               Admission.unsubscribe(admission, unsubscribe(), context)

      assert :not_found = SubscriptionStore.get(fixture.store, key)
      assert Process.alive?(rebuilding)
    after
      :ok = :sys.resume(rebuilding)
    end

    assert_receive {:DOWN, ^worker_monitor, :process, ^rebuilding, :normal}
  end

  test "a subscribe waiting for its route lock respects closed event admission", fixture do
    observer = self()
    store = fixture.store

    authorize = fn _arguments, _context ->
      send(observer, :authorized)
      :ok
    end

    runtime = runtime(fixture, events: [event(webhook: true, authorize: authorize)])
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    resource = {Routes, store, key.id}
    lock = {resource, self()}
    assert :global.set_lock(lock, [node()], 0)
    trace = :trace.session_create(:events_webhook_route_lock, self(), [])

    request =
      try do
        queued =
          Task.async(fn ->
            receive do
              :start_request -> dispatch(runtime, @subscribe, subscribe())
            end
          end)

        assert 1 =
                 :trace.function(
                   trace,
                   {:global, :set_lock, 3},
                   [{[{resource, :_}, :_, 0], [], [{:return_trace}]}],
                   [:global]
                 )

        assert 1 = :trace.process(trace, queued.pid, true, [:call, :set_on_spawn])
        send(queued.pid, :start_request)
        assert_receive :authorized
        assert_receive {:trace, _route, :return_from, {:global, :set_lock, 3}, false}
        assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
        queued
      after
        :trace.session_destroy(trace)
        :global.del_lock(lock, [node()])
      end

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(request)

    assert :not_found = SubscriptionStore.get(store, key)
    refute_received {:opened, _, _}
    refute_received :authorized
  end

  test "closing event admission refuses a grant after its source has started", fixture do
    observer = self()
    start_source = opener(fixture, observer)

    open = fn record, replay, context ->
      result = start_source.(record, replay, context)
      send(observer, {:source_started, self()})

      receive do
        :finish_source -> result
      end
    end

    runtime = runtime(fixture, open: open)
    request = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    assert_receive {:opened, worker, _replay}
    assert_receive {:source_started, source}
    assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)
    send(source, :finish_source)

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(request)

    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert :not_found = SubscriptionStore.get(fixture.store, key)
    refute Process.alive?(worker)
  end

  test "closing event admission refuses a refresh after its worker snapshot", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    params =
      subscribe()
      |> put_in(["delivery", "secret"], "whsec_" <> Base.encode64(:binary.copy(<<5>>, 32)))
      |> Map.put("ttlMs", 60_000)

    :ok = :sys.install(worker, {:hold_admission_snapshot, &hold_refresh_snapshot/3, self()})
    request = Task.async(fn -> dispatch(runtime, @subscribe, params) end)

    try do
      assert_receive {:holding_refresh_snapshot, ^worker, _caller}
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)
    after
      send(worker, :finish_refresh_snapshot)
    end

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(request)

    assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)
    assert {:ok, ^worker} = SubscriptionStore.worker(fixture.store, original)
    assert %{"result" => %{}} = dispatch(runtime, @unsubscribe, unsubscribe())
  end

  test "retiring during a rebuild sends the old committed grant's notice", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)
    assert {:ok, message} = Message.new(key.id, %{"type" => "gap", "cursor" => "before"})

    observer = self()
    start_source = opener(fixture, observer)

    open = fn record, replay, context ->
      result = start_source.(record, replay, context)
      send(observer, {:source_started, self()})

      receive do
        :finish_source -> result
      end
    end

    params =
      put_in(
        subscribe(),
        ["delivery", "secret"],
        "whsec_" <> Base.encode64(:binary.copy(<<5>>, 32))
      )

    request = Task.async(fn -> dispatch(runtime(fixture, open: open), @subscribe, params) end)
    assert_receive {:opened, rebuilding, _}
    assert_receive {:source_started, source}

    try do
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

      assert {:ok, :acknowledged} =
               Delivery.retire_event(fixture.store, original,
                 authorize: fn _key -> :ok end,
                 send: fn @url, attempt ->
                   refute Process.alive?(rebuilding)
                   assert :not_found = SubscriptionStore.sign(fixture.store, original, message)

                   headers = Map.new(attempt.headers)

                   terminal = %Message{
                     id: headers["webhook-id"],
                     subscription_id: key.id,
                     body: attempt.body
                   }

                   assert {:ok, ^attempt} =
                            Message.sign(terminal, original.secret,
                              timestamp: String.to_integer(headers["webhook-timestamp"])
                            )

                   {:ok, 204}
                 end
               )
    after
      send(source, :finish_source)
    end

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(request)

    assert :not_found = SubscriptionStore.get(fixture.store, key)
  end

  test "retirement before the source attaches its worker returns event NotFound", fixture do
    observer = self()
    start_source = opener(fixture, observer)

    open = fn record, replay, context ->
      send(observer, {:before_attach, self()})

      receive do
        :attach -> start_source.(record, replay, context)
      end
    end

    request =
      Task.async(fn -> dispatch(runtime(fixture, open: open), @subscribe, subscribe()) end)

    assert_receive {:before_attach, source}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)

    try do
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

      assert {:ok, :no_notice} =
               Delivery.retire_event(fixture.store, key,
                 authorize: fn _ -> flunk("uncommitted grant authorized a notice") end,
                 send: fn _, _ -> flunk("uncommitted grant sent a notice") end
               )

      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :open)
    after
      send(source, :attach)
    end

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(request)
  end

  test "retirement while a rebuild reservation is pending prevents opening its source",
       fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    observer = self()

    open = fn _record, _replay, _context ->
      send(observer, :opened_retired_source)
      {:error, Error.internal("Source offline")}
    end

    :ok =
      :sys.install(
        fixture.store,
        {:hold_rebuild_reservation, &suspend_reservation_caller/3, self()}
      )

    rebuild =
      Task.async(fn -> dispatch(runtime(fixture, open: open), @subscribe, subscribe()) end)

    assert_receive {:reservation_caller_suspended, caller}

    try do
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

      assert {:ok, :acknowledged} =
               Delivery.retire_event(fixture.store, key,
                 authorize: fn _key -> :ok end,
                 send: fn @url, _attempt -> {:ok, 204} end
               )

      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :open)
    after
      resume_store_caller(fixture.store, caller)
    end

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(rebuild)

    refute_received :opened_retired_source
  end

  test "a refresh whose reservation reply is pending preserves event NotFound at its deadline",
       fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, record} = SubscriptionStore.get(fixture.store, key)

    :ok =
      :sys.install(
        fixture.store,
        {:retire_before_snapshot, &suspend_reservation_caller/3, self()}
      )

    refresh = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    assert_receive {:reservation_caller_suspended, caller}

    try do
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

      assert {:ok, :acknowledged} =
               Delivery.retire_event(fixture.store, record,
                 authorize: fn _key -> :ok end,
                 send: fn @url, _attempt -> {:ok, 204} end
               )

      refute Process.alive?(worker)
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :open)
      assert :ok = :sys.suspend(fixture.store)

      assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
               Task.await(refresh, 12_000)
    after
      :ok = :sys.resume(fixture.store)
      if Process.alive?(caller), do: resume_store_caller(fixture.store, caller)
    end
  end

  test "a refresh with a completed snapshot preserves event NotFound at its deadline", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)

    :ok = :sys.install(worker, {:hold_retirement_snapshot, &hold_refresh_snapshot/3, self()})
    refresh = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    assert_receive {:holding_refresh_snapshot, ^worker, caller}
    :erlang.suspend_process(caller)

    try do
      send(worker, :finish_refresh_snapshot)
      assert "source-start" = Worker.cursor(worker)
      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

      assert {:ok, :acknowledged} =
               Delivery.retire_event(fixture.store, key,
                 authorize: fn _key -> :ok end,
                 send: fn @url, _attempt -> {:ok, 204} end
               )

      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :open)
      assert :ok = :sys.suspend(fixture.store)

      assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
               Task.await(refresh, 12_000)
    after
      :ok = :sys.resume(fixture.store)
      if Process.alive?(caller), do: :erlang.resume_process(caller)
    end
  end

  test "a failed rebuild preserves event NotFound when admission reopens after rollback",
       fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert :ok = GenServer.stop(worker)
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)
    observer = self()
    start_source = opener(fixture, observer)

    open = fn record, replay, context ->
      start_source.(record, replay, context)
      send(observer, {:before_source_failure, self()})

      receive do
        :fail_source -> {:error, Error.internal("Source offline")}
      end
    end

    request =
      Task.async(fn -> dispatch(runtime(fixture, open: open), @subscribe, subscribe()) end)

    assert_receive {:opened, _replacement, _replay}
    assert_receive {:before_source_failure, source}
    assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

    :ok = :sys.install(fixture.store, {:hold_abort, &suspend_abort_caller/3, self()})
    send(source, :fail_source)
    assert_receive {:abort_caller_suspended, caller}

    try do
      assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)

      assert {:ok, :acknowledged} =
               Delivery.retire_event(fixture.store, original,
                 authorize: fn _key -> :ok end,
                 send: fn @url, _attempt -> {:ok, 204} end
               )

      assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :open)
    after
      resume_store_caller(fixture.store, caller)
    end

    assert %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}} =
             Task.await(request)
  end

  test "refresh backfills retirement state on an existing lease after a code upgrade", fixture do
    runtime = runtime(fixture)

    assert %{"result" => %{"id" => id}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    :sys.replace_state(fixture.store, fn state ->
      entries =
        Map.new(state.entries, fn {scope, record} ->
          {scope, Map.delete(record, :retirement)}
        end)

      %{state | entries: entries}
    end)

    assert %{"result" => %{"id" => ^id}} = dispatch(runtime, @subscribe, subscribe())
    assert {:ok, refreshed} = SubscriptionStore.get(fixture.store, key)
    assert refreshed.lease == original.lease
    assert refreshed.secret == original.secret
    assert Process.alive?(worker)

    assert :ok = SubscriptionStore.set_event_admission(fixture.store, @name, :closed)

    assert {:ok, :acknowledged} =
             Delivery.retire_event(fixture.store, original,
               authorize: fn _key -> :ok end,
               send: fn @url, _attempt -> {:ok, 204} end
             )

    assert SubscriptionStore.retired?(refreshed)
    refute Process.alive?(worker)
  end

  test "an expired refresh leaves the live lease and its signing secret unchanged", fixture do
    assert %{"result" => %{}} = dispatch(runtime(fixture), @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)
    secret = "whsec_" <> Base.encode64(:binary.copy(<<5>>, 32))
    outcome = RouteOutcome.new(0)

    assert {:error, :activation_expired} =
             SubscriptionStore.refresh(
               fixture.store,
               original,
               worker,
               secret,
               60_000,
               outcome,
               {nil, nil}
             )

    assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)
    assert Process.alive?(worker)
  end

  test "a failed safe cursor read leaves the live lease and its signing secret unchanged",
       fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    params =
      subscribe()
      |> put_in(["delivery", "secret"], "whsec_" <> Base.encode64(:binary.copy(<<5>>, 32)))
      |> Map.put("ttlMs", 60_000)

    :ok = :sys.suspend(worker)

    try do
      assert %{"error" => %{"code" => -32_603}} = dispatch(runtime, @subscribe, params)
      assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)
    after
      :ok = :sys.resume(worker)
    end

    assert %{"result" => %{"cursor" => "source-start"}} = dispatch(runtime, @subscribe, params)
    assert {:ok, refreshed} = SubscriptionStore.get(fixture.store, key)
    assert refreshed.secret == params["delivery"]["secret"]
  end

  test "a stalled store cannot retain the route lock or admit an abandoned request", fixture do
    runtime = runtime(fixture)
    :ok = :sys.suspend(fixture.store)

    try do
      assert %{
               "error" => %{
                 "code" => -32_603,
                 "message" => "Events webhook subscription unavailable"
               }
             } = dispatch(runtime, @subscribe, subscribe())
    after
      :ok = :sys.resume(fixture.store)
    end

    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert :not_found = SubscriptionStore.get(fixture.store, key)

    assert %{"result" => %{"cursor" => "source-start"}} =
             dispatch(runtime, @subscribe, subscribe())

    assert_receive {:opened, _worker, _replay}
  end

  test "route admission leaves an existing manually managed lease unchanged", fixture do
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    secret = subscribe()["delivery"]["secret"]
    assert {:ok, :created, original} = SubscriptionStore.put_verified(fixture.store, key, secret)

    assert %{"error" => %{"code" => -32_603}} =
             dispatch(runtime(fixture), @subscribe, subscribe())

    assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)
    refute_received {:opened, _worker, _replay}
  end

  test "an abandoned or replaced unsubscribe cannot remove a live lease", fixture do
    assert %{"result" => %{}} = dispatch(runtime(fixture), @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, record} = SubscriptionStore.get(fixture.store, key)

    assert {:error, :activation_expired} =
             SubscriptionStore.delete_for_route(fixture.store, record, RouteOutcome.new(0))

    assert :not_found =
             SubscriptionStore.delete_for_route(
               fixture.store,
               %{record | lease: make_ref()},
               RouteOutcome.new(5_000)
             )

    assert {:ok, ^record} = SubscriptionStore.get(fixture.store, key)
    assert Process.alive?(worker)
  end

  test "an expired activation commit cannot release a pending worker", fixture do
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    secret = subscribe()["delivery"]["secret"]
    assert {:ok, nil, record} = SubscriptionStore.reserve(fixture.store, key, secret, nil)
    start_source = opener(fixture, self())
    assert {:ok, false} = start_source.(record, %{}, nil)
    assert_receive {:opened, worker, _replay}
    assert :ok = Worker.enqueue(worker, occurrence())

    assert :not_found =
             SubscriptionStore.commit_activation(
               fixture.store,
               record,
               RouteOutcome.new(0),
               "source-start",
               false
             )

    refute_receive {:sent, _body}, 100
    outcome = RouteOutcome.new(5_000)

    assert {:ok, {_id, _expires, "source-start", false, nil}} =
             committed =
             SubscriptionStore.commit_activation(
               fixture.store,
               record,
               outcome,
               "source-start",
               false
             )

    assert ^committed = RouteOutcome.resolve(outcome, {:error, :route_timeout})
    assert_receive {:sent, %{"eventId" => "counter-1"}}
  end

  test "a committed activation is returned when the route task cannot reply", fixture do
    observer = self()

    :ok =
      :sys.install(fixture.store, {&suspend_activation_caller/3, observer})

    request = Task.async(fn -> dispatch(runtime(fixture), @subscribe, subscribe()) end)
    assert_receive {:suspended_activation_caller, _caller}

    assert %{"result" => %{"cursor" => "source-start", "truncated" => false}} =
             Task.await(request, 12_000)

    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, _record} = SubscriptionStore.get(fixture.store, key)
  end

  test "a route cannot recover an outcome published by a store that exited" do
    outcome = RouteOutcome.new(5_000)

    {store, monitor} =
      spawn_monitor(fn -> assert RouteOutcome.commit(outcome, {:ok, :mutation}) end)

    assert_receive {:DOWN, ^monitor, :process, ^store, :normal}
    assert {:error, :store_unavailable} = RouteOutcome.resolve(outcome, {:error, :timeout})
  end

  test "a cancelled route cannot rotate the signing secret or remove a lease", fixture do
    runtime = runtime(fixture)
    assert %{"result" => %{}} = dispatch(runtime, @subscribe, subscribe())
    assert_receive {:opened, worker, _replay}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert {:ok, original} = SubscriptionStore.get(fixture.store, key)

    refresh = RouteOutcome.new(5_000)
    remove = RouteOutcome.new(5_000)
    assert :timed_out = RouteOutcome.resolve(refresh, :timed_out)
    assert :timed_out = RouteOutcome.resolve(remove, :timed_out)
    secret = "whsec_" <> Base.encode64(:binary.copy(<<5>>, 32))

    assert {:error, :activation_expired} =
             SubscriptionStore.refresh(
               fixture.store,
               original,
               worker,
               secret,
               60_000,
               refresh,
               {nil, nil}
             )

    assert {:error, :activation_expired} =
             SubscriptionStore.delete_for_route(fixture.store, original, remove)

    assert {:ok, ^original} = SubscriptionStore.get(fixture.store, key)
    assert Process.alive?(worker)
  end

  test "a stalled opener cannot hold unsubscribe or a retry indefinitely", fixture do
    observer = self()

    stalled = fn _record, _replay, _context ->
      send(observer, :opening)

      receive do
        :never_sent -> {:ok, false}
      end
    end

    runtime = runtime(fixture, open: stalled)
    request = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    assert_receive :opening
    cleanup = Task.async(fn -> dispatch(runtime, @unsubscribe, unsubscribe()) end)

    assert %{"error" => %{"code" => -32_603, "message" => "Events webhook source open timed out"}} =
             Task.await(request, 7_000)

    assert %{"error" => %{"code" => -32_023}} = Task.await(cleanup, 7_000)

    assert %{"result" => %{"cursor" => "source-start"}} =
             dispatch(runtime(fixture), @subscribe, subscribe())
  end

  test "activation starts delivery of occurrences buffered by the opener", fixture do
    start_source = opener(fixture, self())

    open = fn record, replay, context ->
      result = start_source.(record, replay, context)
      assert {:ok, worker} = SubscriptionStore.worker(fixture.store, record)
      assert :ok = Worker.enqueue(worker, occurrence())
      result
    end

    assert %{"result" => %{"cursor" => "source-start"}} =
             dispatch(runtime(fixture, open: open), @subscribe, subscribe())

    assert_receive {:opened, worker, _replay}
    assert_receive {:sent, %{"eventId" => "counter-1"}}
    assert_receive {:snodo_webhook_delivery, ^worker, :acknowledged}
  end

  test "request termination during startup stops its worker and frees the lease", fixture do
    observer = self()
    start_source = opener(fixture, observer)

    interrupted = fn record, replay, context ->
      start_source.(record, replay, context)

      receive do
        :finish_open -> {:ok, false}
      end
    end

    runtime = runtime(fixture, open: interrupted)

    {request, request_monitor} =
      spawn_monitor(fn -> dispatch(runtime, @subscribe, subscribe()) end)

    assert_receive {:opened, worker, _replay}
    worker_monitor = Process.monitor(worker)

    Process.exit(request, :kill)
    assert_receive {:DOWN, ^request_monitor, :process, ^request, :killed}
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, @region)
    assert :not_found = SubscriptionStore.get(fixture.store, key)

    assert %{"result" => %{"cursor" => "source-start"}} =
             dispatch(runtime(fixture), @subscribe, subscribe())

    assert_receive {:opened, replacement, _replay}
    assert Process.alive?(replacement)
  end

  test "overlapping subscriptions open one source and return the same lease", fixture do
    observer = self()
    start_source = opener(fixture, observer)

    blocked = fn record, replay, context ->
      send(observer, {:opening, self()})

      receive do
        :open -> start_source.(record, replay, context)
      end
    end

    runtime = runtime(fixture, open: blocked)
    first = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    assert_receive {:opening, opener}
    second = Task.async(fn -> dispatch(runtime, @subscribe, subscribe()) end)
    send(opener, :open)

    assert %{"result" => %{"id" => id}} = Task.await(first)
    assert %{"result" => %{"id" => ^id}} = Task.await(second)
    assert_receive {:opened, _worker, _replay}
    refute_received {:opening, _}
  end

  defp suspend_abandoned_replacement(fixture) do
    start_source = opener(fixture, self())

    pending = fn record, replay, context ->
      result = start_source.(record, replay, context)

      receive do
        :finish_open -> result
      end
    end

    {request, request_monitor} =
      spawn_monitor(fn -> dispatch(runtime(fixture, open: pending), @subscribe, subscribe()) end)

    assert_receive {:opened, rebuilding, _}
    worker_monitor = Process.monitor(rebuilding)
    [%{owner: reservation_owner}] = Map.values(:sys.get_state(fixture.store).pending)
    reservation_monitor = Process.monitor(reservation_owner)
    assert :ok = :sys.suspend(rebuilding)

    Process.exit(request, :kill)
    assert_receive {:DOWN, ^request_monitor, :process, ^request, :killed}
    assert_receive {:DOWN, ^reservation_monitor, :process, ^reservation_owner, :killed}
    {rebuilding, worker_monitor}
  end

  defp hold_refresh_snapshot(
         observer,
         {:in, {:"$gen_call", {caller, _tag}, :refresh_snapshot}},
         _name
       ) do
    monitor = Process.monitor(observer)
    send(observer, {:holding_refresh_snapshot, self(), caller})

    receive do
      :finish_refresh_snapshot ->
        Process.demonitor(monitor, [:flush])
        :done

      {:DOWN, ^monitor, :process, ^observer, _reason} ->
        :done
    end
  end

  defp hold_refresh_snapshot(observer, _event, _name), do: observer

  defp suspend_reservation_caller(
         observer,
         {:in,
          {:"$gen_call", {caller, _tag}, {:put, _record, _ttl, {:reserve, _deadline, _outcome}}}},
         _name
       ) do
    :erlang.suspend_process(caller)
    send(observer, {:reservation_caller_suspended, caller})
    :done
  end

  defp suspend_reservation_caller(observer, _event, _name), do: observer

  defp suspend_abort_caller(
         observer,
         {:in, {:"$gen_call", {caller, _tag}, {:abort_activation, _, _}}},
         _name
       ) do
    :erlang.suspend_process(caller)
    send(observer, {:abort_caller_suspended, caller})
    :done
  end

  defp suspend_abort_caller(observer, _event, _name), do: observer

  defp resume_store_caller(store, caller) do
    :sys.replace_state(store, fn state ->
      :erlang.resume_process(caller)
      state
    end)
  end

  defp suspend_activation_caller(observer, {:in, {:"$gen_call", {caller, _tag}, request}}, _name)
       when elem(request, 0) == :commit_activation do
    :erlang.suspend_process(caller)
    send(observer, {:suspended_activation_caller, caller})
    observer
  end

  defp suspend_activation_caller(observer, _event, _name), do: observer

  defp runtime(fixture, opts \\ []) do
    webhooks = [
      store: fixture.store,
      allowlist: [{"alice", @url}],
      get_principal:
        Keyword.get(opts, :get_principal, fn context -> context.auth && context.auth["sub"] end),
      open: Keyword.get(opts, :open, opener(fixture, self()))
    ]

    settings = [
      events: Keyword.get(opts, :events, [event(webhook: true)]),
      webhooks: Keyword.get(opts, :webhooks, webhooks)
    ]

    Server.Runtime.new(
      router: Router.new(),
      protocols: [V2026_07_28],
      server_info: %{"name" => "events-webhook-routes", "version" => "1"},
      extensions: [Events.extension(settings)]
    )
  end

  defp event(opts) do
    descriptor = %{
      "name" => @name,
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"region" => %{"type" => "string", "x-mcp-header" => "Region"}}
      },
      "payloadSchema" => %{"type" => "object"}
    }

    {descriptor, Keyword.put_new(opts, :authorize, fn _arguments, _context -> :ok end)}
  end

  defp empty_poll(_request, _context), do: {:ok, %{"events" => [], "cursor" => "head"}}

  defp delivery_status(runtime) do
    assert %{"result" => %{"deliveryStatus" => status}} =
             dispatch(runtime, @subscribe, subscribe())

    status
  end

  defp opener(fixture, observer) do
    opener(fixture, observer, fn @url, request ->
      send(observer, {:sent, JSON.decode!(request.body)})
      {:ok, 204}
    end)
  end

  defp opener(fixture, observer, sender, cursor \\ "source-start") do
    fn record, replay, _context ->
      options = [
        store: fixture.store,
        record: record,
        cursor: cursor,
        observer: observer,
        authorize: fn _ -> :ok end,
        send: sender
      ]

      assert {:ok, worker} = DynamicSupervisor.start_child(fixture.supervisor, {Worker, options})
      send(observer, {:opened, worker, replay})
      {:ok, replay["cursor"] == "old"}
    end
  end

  defp dispatch(runtime, method, params \\ %{}, principal \\ "alice") do
    assert {:ok, response} =
             Server.dispatch(runtime, request(method, params), %TransportContext{
               transport: :direct,
               metadata: %{auth: auth(principal)}
             })

    response
  end

  defp http(runtime, method, params, headers) do
    http_request = %StreamableHTTP.Request{
      method: "POST",
      path: "/mcp",
      headers: [
        {"accept", "application/json, text/event-stream"},
        {"content-type", "application/json"},
        {"mcp-method", method},
        {"mcp-protocol-version", "2026-07-28"} | headers
      ],
      body: JSON.encode!(request(method, params))
    }

    case StreamableHTTP.prepare(runtime, http_request) do
      {:ok, prepared} ->
        StreamableHTTP.execute(runtime, put_in(prepared.transport.metadata[:auth], auth("alice")))

      {:response, response} ->
        response
    end
  end

  defp auth(nil), do: nil
  defp auth(principal), do: %{"sub" => principal}

  defp request(method, params) do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", V2026_07_28.request_metadata(%{}))
    }
  end

  defp subscribe do
    %{
      "name" => @name,
      "arguments" => @region,
      "delivery" => %{
        "mode" => "webhook",
        "url" => @url,
        "secret" => "whsec_" <> Base.encode64(:binary.copy(<<7>>, 32))
      }
    }
  end

  defp unsubscribe, do: %{"name" => @name, "arguments" => @region, "delivery" => %{"url" => @url}}

  defp occurrence do
    %{
      "name" => @name,
      "eventId" => "counter-1",
      "timestamp" => "2026-12-27T00:00:00Z",
      "data" => %{}
    }
  end
end
