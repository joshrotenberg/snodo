defmodule Snodo.Extensions.Events.WebhookWatermarkTest do
  use ExUnit.Case, async: true

  alias Snodo.Extensions.Events.Webhook.{Message, Watermark}

  test "a later acknowledgement cannot skip an earlier pending delivery" do
    assert {:ok, state} = Watermark.new("start")
    assert {:ok, first, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, "first")
    assert {:ok, second, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, "second")
    assert {:ok, third, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, "third")

    state = Watermark.settle(state, second)
    assert Watermark.cursor(state) == "start"
    assert Watermark.settle(state, second) == state
    assert Watermark.settle(state, make_ref()) == state

    state = Watermark.settle(state, first)
    assert Watermark.cursor(state) == "second"

    state = Watermark.settle(state, third)
    assert Watermark.cursor(state) == "third"
    assert Watermark.settle(state, first) == state
  end

  test "a batch checkpoint waits for all occurrences even when the first succeeds" do
    assert {:ok, state} = Watermark.new("start")
    assert {:ok, first, state} = Watermark.track(state)
    assert {:ok, second, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, "batch")

    state = Watermark.settle(state, first)
    assert Watermark.cursor(state) == "start"

    assert {:ok, message} =
             Message.new("sub_test", %{
               "eventId" => "second-event",
               "name" => "counter.changed",
               "timestamp" => "2026-12-26T22:00:00Z",
               "data" => %{},
               "cursor" => Watermark.cursor(state)
             })

    secret = "whsec_" <> Base.encode64(:binary.copy(<<7>>, 32))
    assert {:ok, attempt} = Message.sign(message, secret)
    assert %{"cursor" => "start"} = JSON.decode!(attempt.body)

    assert Watermark.cursor(Watermark.settle(state, second)) == "batch"
    assert {:ok, retry} = Message.sign(message, secret)
    assert retry.body == attempt.body
  end

  test "quiet checkpoints advance when the covered deliveries settle" do
    assert {:ok, state} = Watermark.new("start")
    assert {:ok, state} = Watermark.advance(state, "quiet-before")
    assert Watermark.cursor(state) == "quiet-before"
    assert {:ok, first, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, "quiet-middle")
    assert {:ok, state} = Watermark.advance(state, "quiet-after")
    assert {:ok, second, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, "second")
    assert Watermark.cursor(state) == "quiet-before"

    state = Watermark.settle(state, first)
    assert Watermark.cursor(state) == "quiet-after"
    assert Watermark.cursor(Watermark.settle(state, second)) == "second"
  end

  test "quiet checkpoints also cover a completed tail waiting behind a pending head" do
    assert {:ok, state} = Watermark.new("start")
    assert {:ok, first, state} = Watermark.track(state)
    assert {:ok, second, state} = Watermark.track(state)
    state = Watermark.settle(state, second)
    assert {:ok, state} = Watermark.advance(state, "quiet")
    assert Watermark.cursor(state) == "start"
    assert Watermark.cursor(Watermark.settle(state, first)) == "quiet"
  end

  test "sources keep their cursor mode and reject malformed cursors" do
    assert {:error, :invalid_cursor} = Watermark.new(:now)
    assert {:error, :invalid_cursor} = Watermark.new(<<255>>)

    assert {:ok, state} = Watermark.new(nil)
    assert {:error, :invalid_cursor} = Watermark.advance(state, "unexpected")
    assert {:ok, delivery, state} = Watermark.track(state)
    assert {:ok, state} = Watermark.advance(state, nil)
    assert Watermark.cursor(Watermark.settle(state, delivery)) == nil

    assert {:ok, state} = Watermark.new("start")
    assert {:error, :invalid_cursor} = Watermark.advance(state, nil)
    assert {:error, :invalid_cursor} = Watermark.advance(state, <<255>>)
    assert Watermark.cursor(state) == "start"
  end

  test "capacity includes settled entries that cannot be removed yet" do
    assert {:ok, state} = Watermark.new("start")
    assert {:ok, first, state} = Watermark.track(state)

    state =
      Enum.reduce(1..255, state, fn _, current ->
        assert {:ok, delivery, current} = Watermark.track(current)
        Watermark.settle(current, delivery)
      end)

    assert {:ok, state} = Watermark.advance(state, "drained")
    assert {:error, :delivery_limit} = Watermark.track(state)
    assert Watermark.cursor(state) == "start"

    state = Watermark.settle(state, first)
    assert Watermark.cursor(state) == "drained"
    assert {:ok, _delivery, _state} = Watermark.track(state)
  end
end
