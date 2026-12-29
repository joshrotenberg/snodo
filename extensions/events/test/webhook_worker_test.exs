defmodule Snodo.Extensions.Events.WebhookWorkerTest do
  use ExUnit.Case, async: true

  alias Snodo.Context
  alias Snodo.Extensions.Events.Webhook.{Admission, SubscriptionStore, Worker}
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Transport.Context, as: TransportContext

  @url "https://receiver.example/hooks"
  @name "counter.changed"

  setup do
    clock = :atomics.new(1, [])
    time = fn -> {:atomics.get(clock, 1), System.system_time(:millisecond)} end
    store = start_supervised!({SubscriptionStore, clock: time})
    context = context()

    admission =
      Admission.new!(store,
        get_principal: fn context -> context.auth["sub"] end,
        authorize: fn @name, %{}, _context -> :ok end,
        allowlist: [{"alice", @url}]
      )

    assert {:ok, :created, record} = Admission.subscribe(admission, subscribe(), context)
    %{store: store, record: record, admission: admission, context: context, clock: clock}
  end

  test "serializes attempts and advances the cursor across a completed batch", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    assert :ok = Worker.enqueue(worker, occurrence("first"))
    assert_receive {:post, first, %{"eventId" => "first", "cursor" => "before"}}

    assert :ok = Worker.enqueue(worker, occurrence("second"))
    assert :ok = Worker.checkpoint(worker, "after-batch")
    assert Worker.cursor(worker) == "before"
    refute_received {:post, _, %{"eventId" => "second"}}

    send(first, {:respond, 204})
    assert_receive {:snodo_webhook_delivery, ^worker, :acknowledged}
    assert_receive {:post, second, %{"eventId" => "second", "cursor" => "before"}}
    assert Worker.cursor(worker) == "before"

    send(second, {:respond, 200})
    assert_receive {:snodo_webhook_delivery, ^worker, :acknowledged}
    assert Worker.cursor(worker) == "after-batch"
  end

  test "unsubscribe stops an active attempt and discards queued work", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    owner_monitor = Process.monitor(worker)
    assert :ok = Worker.enqueue(worker, occurrence("active"))
    assert_receive {:post, task, %{"eventId" => "active"}}
    attempt_monitor = Process.monitor(task)
    assert :ok = Worker.enqueue(worker, occurrence("queued"))

    params = %{"name" => @name, "delivery" => %{"url" => @url}}
    store = fixture.store
    :ok = :sys.suspend(worker)
    :erlang.trace(store, true, [:receive])

    unsubscribe =
      Task.async(fn -> Admission.unsubscribe(fixture.admission, params, fixture.context) end)

    try do
      assert_receive {:trace, ^store, :receive, {:"$gen_call", _from, {:delete, _scope}}}
      assert :not_found = SubscriptionStore.get(store, fixture.record.key)
      assert Task.yield(unsubscribe, 0) == nil
    after
      :erlang.trace(store, false, [:receive])
      :sys.resume(worker)
    end

    assert {:ok, _record} = Task.await(unsubscribe)
    assert_receive {:DOWN, ^attempt_monitor, :process, ^task, :killed}
    assert_receive {:DOWN, ^owner_monitor, :process, ^worker, :normal}
    refute_received {:post, _, %{"eventId" => "queued"}}
  end

  test "a refresh invalidates the old timer and the new deadline ends the worker", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    monitor = Process.monitor(worker)
    previous_timer = expiry_message(fixture.store)
    :atomics.put(fixture.clock, 1, 30_000)

    assert {:ok, :refreshed, refreshed} =
             Admission.subscribe(fixture.admission, subscribe(), fixture.context)

    assert refreshed.lease == fixture.record.lease
    current_timer = expiry_message(fixture.store)
    assert previous_timer != current_timer
    :atomics.put(fixture.clock, 1, 60_000)
    send(fixture.store, previous_timer)
    assert {:ok, _record} = SubscriptionStore.get(fixture.store, refreshed.key)
    assert Worker.cursor(worker) == "before"

    assert :ok = Worker.enqueue(worker, occurrence("active"))
    assert_receive {:post, task, %{"eventId" => "active"}}
    attempt_monitor = Process.monitor(task)
    :atomics.put(fixture.clock, 1, 90_000)
    send(fixture.store, current_timer)
    assert_receive {:DOWN, ^attempt_monitor, :process, ^task, :killed}
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
  end

  test "unconfirmed worker shutdown preserves the removed record for source cleanup", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    monitor = Process.monitor(worker)
    params = %{"name" => @name, "delivery" => %{"url" => @url}}
    :ok = :sys.suspend(worker)

    try do
      assert {:error, %Snodo.Error{code: -32_603, cause: {:worker_shutdown_timeout, removed}}} =
               Admission.unsubscribe(fixture.admission, params, fixture.context)

      assert removed.lease == fixture.record.lease
      assert :not_found = SubscriptionStore.get(fixture.store, removed.key)
    after
      :sys.resume(worker)
    end

    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
  end

  test "an attempt timeout cancels the task and leaves its cursor pending", fixture do
    worker = start_worker(fixture, controlled_sender(self()), attempt_timeout_ms: 200)
    assert :ok = Worker.enqueue(worker, occurrence("slow"))
    assert_receive {:post, task, %{"eventId" => "slow"}}
    monitor = Process.monitor(task)
    assert :ok = Worker.checkpoint(worker, "after")

    assert_receive {:DOWN, ^monitor, :process, ^task, :killed}
    assert_receive {:snodo_webhook_delivery, ^worker, {:retry_at, due_at}}
    assert is_integer(due_at)
    assert Worker.cursor(worker) == "before"

    assert {"before",
            %{
              "active" => true,
              "lastDeliveryAt" => nil,
              "lastError" => "timeout",
              "failedSince" => failed_since
            }} = Worker.refresh_snapshot(worker)

    assert {:ok, _time, 0} = DateTime.from_iso8601(failed_since)
  end

  test "a callback redirect remains retryable without a wire failure category", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    assert :ok = Worker.enqueue(worker, occurrence("redirected"))
    assert_receive {:post, task, %{"eventId" => "redirected"}}
    send(task, {:respond, 307})
    assert_receive {:snodo_webhook_delivery, ^worker, {:retry_at, _due_at}}

    assert {"before", %{"active" => true, "lastDeliveryAt" => nil, "lastError" => nil} = status} =
             Worker.refresh_snapshot(worker)

    refute Map.has_key?(status, "failedSince")
  end

  test "a live lease admits only one worker", fixture do
    options = worker_options(fixture, controlled_sender(self()))
    assert {:ok, _worker} = start_supervised({Worker, options})
    assert {:error, {:lease_in_use, _child}} = start_supervised({Worker, options}, id: :duplicate)
  end

  test "replaces an exited worker whose monitor notification has not been handled", fixture do
    sender = controlled_sender(self())
    worker = start_worker(fixture, sender)
    [{scope, watcher}] = Map.to_list(:sys.get_state(fixture.store).watchers)
    assert :ok = GenServer.stop(worker)
    refute Process.alive?(worker)

    :sys.replace_state(fixture.store, fn state ->
      %{state | watchers: Map.put(state.watchers, scope, %{watcher | monitor: make_ref()})}
    end)

    assert {:ok, replacement} =
             start_supervised({Worker, worker_options(fixture, sender)}, id: :replacement)

    assert Worker.cursor(replacement) == "before"
  end

  test "rejects a different event name before delivery", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    other = Map.put(occurrence("other"), "name", "counter.deleted")
    assert {:error, :invalid_payload} = Worker.enqueue(worker, other)
    refute_received {:post, _, _}
  end

  test "loss of the store cancels the active delivery", fixture do
    worker = start_worker(fixture, controlled_sender(self()))
    worker_monitor = Process.monitor(worker)
    assert :ok = Worker.enqueue(worker, occurrence("active"))
    assert_receive {:post, task, %{"eventId" => "active"}}
    attempt_monitor = Process.monitor(task)

    assert :ok = stop_supervised(SubscriptionStore)
    assert_receive {:DOWN, ^attempt_monitor, :process, ^task, :killed}
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}
  end

  test "delivery authorization denial removes the lease even after the retry deadline", fixture do
    owner = self()

    authorize = fn _key ->
      send(owner, {:authorize, self()})

      receive do
        :deny -> :forbidden
      end
    end

    worker = start_worker(fixture, controlled_sender(owner), authorize: authorize)

    monitor = Process.monitor(worker)

    assert :not_found = SubscriptionStore.revoke_worker_lease(fixture.store, fixture.record)
    assert {:ok, _record} = SubscriptionStore.get(fixture.store, fixture.record.key)

    assert :ok = Worker.enqueue(worker, occurrence("denied"))
    assert_receive {:authorize, attempt}

    :sys.replace_state(worker, fn %{worker: %{attempt: ref}} = state ->
      put_in(state.queue.running[ref].deadline, System.monotonic_time(:millisecond) - 1)
    end)

    send(attempt, :deny)
    assert_receive {:snodo_webhook_delivery, ^worker, {:failed, :forbidden}}
    assert :not_found = SubscriptionStore.get(fixture.store, fixture.record.key)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
    refute_received {:post, _, _}

    assert {:ok, :created, replacement} =
             Admission.subscribe(fixture.admission, subscribe(), fixture.context)

    assert replacement.lease != fixture.record.lease
  end

  defp start_worker(fixture, sender, opts \\ []) do
    start_supervised!({Worker, Keyword.merge(worker_options(fixture, sender), opts)})
  end

  defp worker_options(fixture, sender) do
    [
      store: fixture.store,
      record: fixture.record,
      cursor: "before",
      authorize: fn _ -> :ok end,
      send: sender,
      observer: self()
    ]
  end

  defp controlled_sender(observer) do
    fn @url, request ->
      send(observer, {:post, self(), JSON.decode!(request.body)})

      receive do
        {:respond, status} -> {:ok, status}
      end
    end
  end

  defp expiry_message(store) do
    [{scope, watcher}] = Map.to_list(:sys.get_state(store).watchers)
    {:timeout, watcher.timer, {:lease, scope}}
  end

  defp subscribe do
    %{
      "name" => @name,
      "ttlMs" => 60_000,
      "delivery" => %{
        "mode" => "webhook",
        "url" => @url,
        "secret" => "whsec_" <> Base.encode64(:binary.copy(<<7>>, 32))
      }
    }
  end

  defp context do
    %Context{
      protocol: V2026_07_28,
      protocol_version: "2026-07-28",
      transport: %TransportContext{},
      auth: %{"sub" => "alice"}
    }
  end

  defp occurrence(id) do
    %{
      "name" => @name,
      "eventId" => id,
      "timestamp" => "2026-12-27T00:00:00Z",
      "data" => %{}
    }
  end
end
