defmodule Snodo.SessionReplayTest do
  use ExUnit.Case, async: true

  alias Snodo.Session
  alias Snodo.Session.Replay

  test "returns the retained suffix after a cursor in delivery order" do
    {replay, {cursor, ""}} = Replay.start(Replay.options!(true), 0)
    {replay, first} = Replay.append(replay, "first", 1)
    {replay, second} = Replay.append(replay, "second", 2)

    assert {:ok, _replay, [^first, ^second]} = Replay.after_cursor(replay, cursor, 3)
    assert {:ok, _replay, []} = Replay.after_cursor(replay, elem(second, 0), 3)

    {_other, {foreign_cursor, ""}} = Replay.start(Replay.options!(true), 0)
    assert {:error, _replay} = Replay.after_cursor(replay, foreign_cursor, 3)
  end

  test "expires cursors at the time limit and evicts by event count" do
    config = Replay.options!(max_events: 1, ttl_ms: 10)
    {replay, {initial, ""}} = Replay.start(config, 0)
    {replay, {first, "one"} = first_frame} = Replay.append(replay, "one", 1)
    assert {:ok, _replay, [^first_frame]} = Replay.after_cursor(replay, initial, 1)

    {replay, second} = Replay.append(replay, "two", 3)

    assert {:error, _replay} = Replay.after_cursor(replay, initial, 3)
    assert {:ok, _replay, [^second]} = Replay.after_cursor(replay, first, 10)
    assert {:error, pruned} = Replay.after_cursor(replay, first, 11)
    assert Replay.next_expiry(pruned) == 13
    assert replay |> Replay.prune(13) |> Replay.next_expiry() == nil
  end

  test "bounds the payload bytes and rejects a cursor across an oversized event" do
    config = Replay.options!(max_bytes: 6)
    {replay, {initial, ""}} = Replay.start(config, 0)
    {replay, {first, _body}} = Replay.append(replay, "one", 1)
    {replay, second} = Replay.append(replay, "four", 2)

    assert {:error, _replay} = Replay.after_cursor(replay, initial, 2)
    assert {:ok, _replay, [^second]} = Replay.after_cursor(replay, first, 2)

    {replay, {oversized, "too long"}} = Replay.append(replay, "too long", 3)
    assert {:error, _replay} = Replay.after_cursor(replay, elem(second, 0), 3)
    assert {:ok, _replay, []} = Replay.after_cursor(replay, oversized, 3)

    {replay, third} = Replay.append(replay, "later", 4)
    assert {:ok, _replay, [^third]} = Replay.after_cursor(replay, oversized, 4)
  end

  test "stream exit grants demand only when it interrupts an unacknowledged write" do
    monitor = make_ref()
    down = {:DOWN, monitor, :process, self(), :normal}

    state = %{
      stream: %{monitor: monitor, pid: self()},
      writing: nil,
      pending_events: %{},
      subscription: %{worker: self()}
    }

    assert {:noreply, %{stream: nil, writing: nil}} = Session.handle_info(down, state)
    refute_received :mcp_subscription_continue

    assert {:noreply, %{stream: nil, writing: nil}} =
             Session.handle_info(down, %{state | writing: {make_ref(), self()}})

    assert_received :mcp_subscription_continue
  end
end
