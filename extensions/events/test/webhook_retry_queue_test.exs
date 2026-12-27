defmodule Snodo.Extensions.Events.WebhookRetryQueueTest do
  use ExUnit.Case, async: true

  alias Snodo.Extensions.Events.Webhook.{Delivery, RetryQueue, SubscriptionKey, SubscriptionStore}

  setup do
    store = start_supervised!(SubscriptionStore)

    assert {:ok, key} =
             SubscriptionKey.new("alice", "https://receiver.example/hooks", "counter.changed")

    secret = "whsec_" <> Base.encode64(:binary.copy(<<7>>, 32))
    assert {:ok, :created, record} = SubscriptionStore.put_verified(store, key, secret)
    assert {:ok, queue} = RetryQueue.new(record, "before")
    %{store: store, record: record, queue: queue}
  end

  test "a pending retry holds the cursor when a later delivery has been acknowledged", %{
    store: store,
    record: record,
    queue: queue
  } do
    assert {:ok, queue} = RetryQueue.enqueue(queue, event("first"), 0)
    assert {:ok, queue} = RetryQueue.advance(queue, "after-first")
    assert {:ok, queue} = RetryQueue.enqueue(queue, event("second"), 0)
    assert {:ok, queue} = RetryQueue.advance(queue, "after-second")

    assert {:ready, first, first_message, queue} = RetryQueue.take_due(queue, 0)
    assert RetryQueue.deadline(queue, first) == 600_000
    assert {:ready, second, second_message, queue} = RetryQueue.take_due(queue, 0)
    assert %{"eventId" => "first", "cursor" => "before"} = JSON.decode!(first_message.body)
    assert %{"eventId" => "second", "cursor" => "before"} = JSON.decode!(second_message.body)
    assert {:waiting, 600_000, ^queue} = RetryQueue.take_due(queue, 0)

    assert :acknowledged = delivery(store, record, second_message, 204)
    assert {:ok, :acknowledged, queue} = RetryQueue.complete(queue, second, :acknowledged, 1)
    assert RetryQueue.cursor(queue) == "before"

    assert {:retry, :http_5xx} = failed = delivery(store, record, first_message, 503)
    assert {:ok, {:retry_at, 5_002}, queue} = RetryQueue.complete(queue, first, failed, 2)
    assert {:waiting, 5_002, ^queue} = RetryQueue.take_due(queue, 5_001)
    assert {:ready, retry, ^first_message, queue} = RetryQueue.take_due(queue, 5_002)
    assert RetryQueue.deadline(queue, retry) == 600_000
    assert retry != first
    assert {:error, :unknown_attempt} = RetryQueue.complete(queue, first, :acknowledged, 5_002)

    assert :acknowledged = delivery(store, record, first_message, 200)
    assert {:ok, :acknowledged, queue} = RetryQueue.complete(queue, retry, :acknowledged, 5_003)
    assert RetryQueue.cursor(queue) == "after-second"
    assert {:error, :unknown_attempt} = RetryQueue.complete(queue, retry, :acknowledged, 5_004)
  end

  test "uses four delays and settles the delivery after the fifth failure", %{queue: queue} do
    assert {:ok, queue} = RetryQueue.enqueue(queue, event("event"), 0)
    assert {:ok, queue} = RetryQueue.advance(queue, "after")
    assert {:ready, first, message, queue} = RetryQueue.take_due(queue, 0)

    {last, queue} =
      Enum.reduce(
        [{0, 5_000}, {5_000, 35_000}, {35_000, 155_000}, {155_000, 455_000}],
        {first, queue},
        fn {now, due}, {attempt, current} ->
          assert {:ok, {:retry_at, ^due}, current} =
                   RetryQueue.complete(current, attempt, {:retry, :timeout}, now)

          assert RetryQueue.cursor(current) == "before"
          assert {:waiting, ^due, ^current} = RetryQueue.take_due(current, due - 1)
          assert {:ready, retry, ^message, current} = RetryQueue.take_due(current, due)
          {retry, current}
        end
      )

    assert {:ok, {:abandoned, :retry_exhausted}, queue} =
             RetryQueue.complete(queue, last, {:retry, :timeout}, 455_001)

    assert RetryQueue.cursor(queue) == "after"
    assert {:waiting, nil, ^queue} = RetryQueue.take_due(queue, 455_002)
  end

  test "the retry window rejects both a late reschedule and a late dispatch", %{queue: queue} do
    assert {:ok, queue} = RetryQueue.enqueue(queue, event("event"), 0)
    assert {:ok, queue} = RetryQueue.advance(queue, "after")
    assert {:ready, attempt, _message, queue} = RetryQueue.take_due(queue, 1_000_000)

    assert {:ok, {:abandoned, :retry_exhausted}, exhausted} =
             RetryQueue.complete(queue, attempt, {:retry, :timeout}, 1_595_000)

    assert RetryQueue.cursor(exhausted) == "after"

    assert {:ok, {:retry_at, 1_005_001}, waiting} =
             RetryQueue.complete(queue, attempt, {:retry, :timeout}, 1_000_001)

    assert {:abandoned, :retry_exhausted, nil, exhausted} =
             RetryQueue.take_due(waiting, 1_600_000)

    assert RetryQueue.cursor(exhausted) == "after"
  end

  test "expires a worker that never completes, advances the cursor, and ignores a late reply", %{
    queue: queue
  } do
    assert {:ok, queue} = RetryQueue.enqueue(queue, event("first"), 0)
    assert {:ok, queue} = RetryQueue.enqueue(queue, event("second"), 0)
    assert {:ok, queue} = RetryQueue.advance(queue, "after")
    assert {:ready, first, _message, queue} = RetryQueue.take_due(queue, 0)
    assert {:ready, second, _message, queue} = RetryQueue.take_due(queue, 3)
    assert {:ok, :acknowledged, queue} = RetryQueue.complete(queue, second, :acknowledged, 4)
    assert RetryQueue.cursor(queue) == "before"
    assert {:waiting, 600_000, ^queue} = RetryQueue.take_due(queue, 599_999)

    assert {:ok, {:abandoned, :retry_exhausted}, completed_late} =
             RetryQueue.complete(queue, first, :acknowledged, 600_000)

    assert RetryQueue.cursor(completed_late) == "after"

    assert {:abandoned, :retry_exhausted, ^first, expired} = RetryQueue.take_due(queue, 600_000)
    assert RetryQueue.cursor(expired) == "after"
    assert {:waiting, nil, ^expired} = RetryQueue.take_due(expired, 600_000)

    assert {:error, :unknown_attempt} =
             RetryQueue.complete(expired, first, :acknowledged, 600_001)
  end

  test "terminal failures settle and a store outage remains retryable", %{queue: empty} do
    for {outcome, decision} <- [
          {{:abandon, :gone}, {:abandoned, :gone}},
          {{:abandon, :payload_too_large}, {:abandoned, :payload_too_large}},
          {{:error, :forbidden}, {:failed, :forbidden}},
          {{:error, :inactive_subscription}, {:failed, :inactive_subscription}}
        ] do
      assert {:ok, queue} = RetryQueue.enqueue(empty, event("event"), 0)
      assert {:ok, queue} = RetryQueue.advance(queue, "after")
      assert {:ready, attempt, _message, queue} = RetryQueue.take_due(queue, 0)
      assert {:ok, ^decision, queue} = RetryQueue.complete(queue, attempt, outcome, 1)
      assert RetryQueue.cursor(queue) == "after"
    end

    assert {:ok, queue} = RetryQueue.enqueue(empty, event("event"), 0)
    assert {:ready, attempt, _message, queue} = RetryQueue.take_due(queue, 0)

    assert {:ok, {:retry_at, 5_001}, queue} =
             RetryQueue.complete(queue, attempt, {:error, :store_unavailable}, 1)

    assert RetryQueue.cursor(queue) == "before"
  end

  test "retains the watermark capacity and rejects invalid occurrences", %{queue: queue} do
    assert {:error, :invalid_payload} = RetryQueue.enqueue(queue, %{"type" => "gap"}, 0)

    named_control = %{"type" => "gap", "name" => "counter.changed"}
    assert {:error, :invalid_payload} = RetryQueue.enqueue(queue, named_control, 0)

    full =
      Enum.reduce(1..256, queue, fn sequence, state ->
        assert {:ok, ready} = RetryQueue.enqueue(state, event(Integer.to_string(sequence)), 0)
        ready
      end)

    assert {:error, :delivery_limit} = RetryQueue.enqueue(full, event("overflow"), 0)
    assert {:ready, attempt, message, full} = RetryQueue.take_due(full, 0)
    assert %{"eventId" => "1"} = JSON.decode!(message.body)
    assert {:ok, :acknowledged, available} = RetryQueue.complete(full, attempt, :acknowledged, 0)
    assert {:ok, _queue} = RetryQueue.enqueue(available, event("overflow"), 0)
  end

  defp event(id) do
    %{
      "eventId" => id,
      "name" => "counter.changed",
      "timestamp" => "2026-12-27T00:00:00Z",
      "data" => %{}
    }
  end

  defp delivery(store, record, message, status) do
    Delivery.attempt(store, record, message,
      authorize: fn _ -> :ok end,
      send: fn _, attempt ->
        assert attempt.body == message.body
        {:ok, status}
      end
    )
  end
end
