defmodule Snodo.Extensions.Events.WebhookSubscriptionTest do
  use ExUnit.Case, async: true

  alias Snodo.Extensions.Events.Webhook.Delivery

  alias Snodo.Extensions.Events.Webhook.{
    Message,
    RouteOutcome,
    SubscriptionKey,
    SubscriptionStore,
    Worker
  }

  alias SubscriptionStore.Record

  @url "https://subscriber.example/hooks/mcp"
  @name "counter.changed"
  @unix_start 1_798_319_600_000

  test "derived keys compare canonical arguments and retain the exact URL and principal" do
    assert {:ok, first} =
             SubscriptionKey.new("alice", @url, @name, %{
               "labels" => %{"region" => "east", "priority" => 1},
               "weights" => [2, 3.5]
             })

    assert {:ok, equivalent} =
             SubscriptionKey.new("alice", @url, @name, %{
               "weights" => [2.0, 3.5],
               "labels" => %{"priority" => 1.0, "region" => "east"}
             })

    assert first.id == equivalent.id
    assert first.id =~ ~r/\Asub_[A-Za-z0-9_-]+\z/

    for {principal, url, name, arguments} <- [
          {"bob", @url, @name, first.arguments},
          {"alice", @url <> "?", @name, first.arguments},
          {"alice", @url, "counter.reset", first.arguments},
          {"alice", @url, @name, %{first.arguments | "weights" => [3.5, 2]}}
        ] do
      assert {:ok, distinct} = SubscriptionKey.new(principal, url, name, arguments)
      refute distinct.id == first.id
    end
  end

  test "identity requires a principal, an HTTPS endpoint, and bounded JSON arguments" do
    for url <- [
          "http://subscriber.example/hooks",
          "https:///hooks",
          "https://user@subscriber.example/hooks",
          "https://subscriber.example/hooks#local",
          "https://subscriber.example:65536/hooks"
        ] do
      assert {:error, :invalid_key} = SubscriptionKey.new("alice", url, @name)
    end

    assert {:error, :invalid_key} = SubscriptionKey.new(nil, @url, @name)
    assert {:error, :invalid_key} = SubscriptionKey.new("alice", @url, "")
    assert {:error, :invalid_key} = SubscriptionKey.new("alice", @url, @name, %{region: "east"})

    assert {:error, :invalid_key} =
             SubscriptionKey.new("alice", @url, @name, %{"items" => [1 | 2]})

    assert {:error, :key_too_large} =
             SubscriptionKey.new("alice", @url, @name, %{"value" => String.duplicate("a", 16_384)})
  end

  test "rejects imprecise integer and exponent forms beyond the safe numeric boundary" do
    args = fn spelling -> JSON.decode!("{\"value\":#{spelling}}") end

    assert {:ok, integer} =
             SubscriptionKey.new("alice", @url, @name, args.("9007199254740991"))

    assert {:ok, exponent} =
             SubscriptionKey.new("alice", @url, @name, args.("9007199254740991e0"))

    assert integer.id == exponent.id

    for number <- ["100000000000000000000000", "1e23", "-9007199254740992"] do
      assert {:error, :invalid_key} = SubscriptionKey.new("alice", @url, @name, args.(number))
    end
  end

  test "canonicalizes numeric arguments by decoded binary64 value" do
    assert {:ok, integer} =
             SubscriptionKey.new("alice", @url, @name, %{"value" => 9_007_199_254_740_990})

    assert {:ok, rounded} =
             SubscriptionKey.new(
               "alice",
               @url,
               @name,
               JSON.decode!("{\"value\":9007199254740990.5}")
             )

    assert integer.id == rounded.id
  end

  test "retains compact strings and keeps callback details out of diagnostics" do
    {store, _clock} = store()
    padding = String.duplicate("x", 32_768)
    principal = sub_binary(String.duplicate("p", 80), padding)
    url = sub_binary(@url <> "/" <> String.duplicate("u", 80), padding)
    arg = sub_binary(String.duplicate("a", 80), padding)
    secret = sub_binary("whsec_" <> Base.encode64(:binary.copy(<<9>>, 64)), padding)
    assert :binary.referenced_byte_size(url) > byte_size(url)

    assert {:ok, key} = SubscriptionKey.new(principal, url, @name, %{arg => [arg]})
    assert {:ok, :created, record} = SubscriptionStore.put_verified(store, key, secret)
    assert [{arg_key, [arg_value]}] = Map.to_list(record.key.arguments)

    for retained <- [record.key.principal, record.key.url, arg_key, arg_value, record.secret] do
      assert :binary.referenced_byte_size(retained) == byte_size(retained)
    end

    diagnostics = inspect(:sys.get_status(store))

    for sensitive <- [principal, url, arg, secret] do
      refute diagnostics =~ sensitive
    end
  end

  test "a queued reservation with a pre-upgrade record creates a lease" do
    {store, _clock} = store()
    key = key()
    old_record = Map.delete(%Record{key: key, secret: secret(7)}, :retirement)
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert {:ok, nil, record} =
             GenServer.call(store, {:put, old_record, 60_000, {:reserve, deadline}})

    assert {:ok, ^record} = SubscriptionStore.get(store, key)
    refute SubscriptionStore.retired?(record)
  end

  test "refreshes one lease without permitting another principal to read or delete it" do
    {store, clock} = store()
    assert {:ok, alice} = SubscriptionKey.new("alice", @url, @name, %{"priority" => 1})
    assert {:ok, refresh_key} = SubscriptionKey.new("alice", @url, @name, %{"priority" => 1.0})
    bob = key("bob")
    initial_secret = secret(7)

    assert {:ok, :created, created} =
             SubscriptionStore.put_verified(store, alice, initial_secret, 0)

    assert DateTime.to_unix(created.refresh_before, :millisecond) == @unix_start + 60_000
    assert :not_found = SubscriptionStore.get(store, bob)
    assert :not_found = SubscriptionStore.delete(store, %{bob | id: alice.id})
    assert :not_found = SubscriptionStore.get(store, %{bob | id: alice.id})

    advance(clock, 5)

    assert {:ok, :refreshed, refreshed} =
             SubscriptionStore.put_verified(store, refresh_key, initial_secret)

    assert refreshed.key.id == created.key.id
    assert refreshed.key.arguments === created.key.arguments
    assert DateTime.to_unix(refreshed.refresh_before, :millisecond) == @unix_start + 3_600_005
    assert {:ok, ^refreshed} = SubscriptionStore.get(store, alice)
    assert {:ok, ^refreshed} = SubscriptionStore.delete(store, alice)
    assert :not_found = SubscriptionStore.get(store, alice)
  end

  test "aborting a replacement after the previous grant expires leaves no lease" do
    {store, clock} = store()
    key = key()
    assert {:ok, nil, original} = SubscriptionStore.reserve(store, key, secret(7), 60_000)

    worker = start_worker(store, original, :original)

    outcome = RouteOutcome.new(5_000)

    assert {:ok, _reply} =
             SubscriptionStore.commit_activation(store, original, outcome, nil, false)

    assert :ok = GenServer.stop(worker)
    advance(clock, 59_999)

    assert {:ok, nil, replacement} = SubscriptionStore.reserve(store, key, secret(11), 60_000)
    advance(clock, 1)

    assert {:ok, ^replacement} = SubscriptionStore.abort_activation(store, replacement)
    assert :not_found = SubscriptionStore.get(store, key)
  end

  test "an expired grant cannot retire its provisional replacement by reference" do
    {store, clock} = store()
    key = key()
    assert {:ok, nil, original} = SubscriptionStore.reserve(store, key, secret(7), 60_000)
    worker = start_worker(store, original, :original)
    outcome = RouteOutcome.new(5_000)

    assert {:ok, _reply} =
             SubscriptionStore.commit_activation(store, original, outcome, nil, false)

    assert :ok = GenServer.stop(worker)
    advance(clock, 59_999)

    assert {:ok, nil, pending} = SubscriptionStore.reserve(store, key, secret(11), 60_000)
    refute pending.lease == original.lease
    advance(clock, 1)
    assert :ok = SubscriptionStore.set_event_admission(store, key.name, :closed)

    options = [
      authorize: fn _ -> flunk("expired or uncommitted grant authorized a notice") end,
      send: fn _, _ -> flunk("expired or uncommitted grant sent a notice") end
    ]

    assert {:error, :inactive_subscription} = Delivery.retire_event(store, original, options)
    assert {:ok, ^pending} = SubscriptionStore.get(store, key)
    assert {:ok, :no_notice} = Delivery.retire_event(store, key, options)
  end

  test "grant expiry does not free a slot until its abandoned replacement stops" do
    {store, clock} = store(limit: 1)
    key = key()
    assert {:ok, nil, original} = SubscriptionStore.reserve(store, key, secret(7), 60_000)
    worker = start_worker(store, original, :original)
    outcome = RouteOutcome.new(5_000)

    assert {:ok, _reply} =
             SubscriptionStore.commit_activation(store, original, outcome, nil, false)

    assert :ok = GenServer.stop(worker)
    advance(clock, 59_999)

    observer = self()

    {owner, owner_monitor} =
      spawn_monitor(fn ->
        send(observer, {:reserved, SubscriptionStore.reserve(store, key, secret(11), 60_000)})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:reserved, {:ok, nil, replacement}}
    closing = start_worker(store, replacement, :replacement)
    closing_monitor = Process.monitor(closing)
    assert :ok = :sys.suspend(closing)

    try do
      send(owner, :finish)
      assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}
      assert {:ok, ^original} = SubscriptionStore.get(store, key)
      advance(clock, 1)

      assert :not_found = SubscriptionStore.get(store, key)

      assert {:error, :activation_pending} =
               SubscriptionStore.reserve(store, key, secret(11), nil)

      assert {:error, :routed_lease} = SubscriptionStore.put_verified(store, key, secret(11))

      assert {:error, :subscription_limit} =
               SubscriptionStore.reserve(store, key("bob"), secret(11), nil)
    after
      :ok = :sys.resume(closing)
    end

    assert_receive {:DOWN, ^closing_monitor, :process, ^closing, :normal}
    assert {:ok, nil, _new_reservation} = SubscriptionStore.reserve(store, key, secret(11), nil)
  end

  test "a cancelled first activation frees its slot while the worker shuts down" do
    {store, _clock} = store(limit: 1)
    key = key()
    observer = self()

    {owner, owner_monitor} =
      spawn_monitor(fn ->
        send(observer, {:reserved, SubscriptionStore.reserve(store, key, secret(7), nil)})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:reserved, {:ok, nil, pending}}
    worker = start_worker(store, pending, :pending)
    worker_monitor = Process.monitor(worker)
    assert :ok = :sys.suspend(worker)

    try do
      send(owner, :finish)
      assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}
      assert :not_found = SubscriptionStore.get(store, key)
      assert {:ok, nil, _new} = SubscriptionStore.reserve(store, key("bob"), secret(11), nil)
    after
      :ok = :sys.resume(worker)
    end

    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}
  end

  test "event admission is scoped by name and uses a separate bounded set" do
    {store, _clock} = store(limit: 1)
    key = key()
    assert {:ok, other} = SubscriptionKey.new("alice", @url, "other.changed")
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:error, :event_admission_limit} =
             SubscriptionStore.set_event_admission(store, other.name, :closed)

    assert {:error, :event_closed} = SubscriptionStore.put_verified(store, key, secret(7))
    assert {:error, :event_closed} = SubscriptionStore.reserve(store, key, secret(7), nil)
    assert {:ok, :created, _record} = SubscriptionStore.put_verified(store, other, secret(7))
    assert {:ok, _record} = SubscriptionStore.delete(store, other)

    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    assert :ok = SubscriptionStore.set_event_admission(store, other.name, :closed)
    assert {:ok, :created, _record} = SubscriptionStore.put_verified(store, key, secret(7))
  end

  test "a store started before event admission settings retains its grants" do
    {store, _clock} = store()
    key = key()
    assert {:ok, :created, original} = SubscriptionStore.put_verified(store, key, secret(7))
    :sys.replace_state(store, &Map.delete(&1, :closed_events))

    assert {:ok, :refreshed, ^original} = SubscriptionStore.put_verified(store, key, secret(7))
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    assert {:error, :event_closed} = SubscriptionStore.put_verified(store, key, secret(11))
    assert {:ok, ^original} = SubscriptionStore.get(store, key)
  end

  test "event admission rejects malformed names and unknown settings" do
    {store, _clock} = store()

    for {name, status} <- [
          {"", :closed},
          {<<255>>, :closed},
          {String.duplicate("x", 16_385), :open},
          {@name, :disabled}
        ] do
      assert {:error, :invalid_event_admission} =
               SubscriptionStore.set_event_admission(store, name, status)
    end
  end

  test "event admission returns store unavailable when the store registry is down" do
    registry = __MODULE__.EventAdmissionRegistry
    start_supervised!({Registry, keys: :unique, name: registry}, id: :event_admission_registry)
    name = {:via, Registry, {registry, :store}}
    start_supervised!({SubscriptionStore, name: name}, restart: :temporary)

    assert :ok = SubscriptionStore.set_event_admission(name, @name, :closed)
    assert :ok = stop_supervised(:event_admission_registry)

    assert {:error, :store_unavailable} =
             SubscriptionStore.set_event_admission(name, @name, :open)
  end

  test "an abandoned event admission change cannot commit after the store resumes" do
    {store, _clock} = store()
    assert :ok = :sys.suspend(store)

    try do
      assert {:error, :store_unavailable} =
               SubscriptionStore.set_event_admission(store, @name, :closed)
    after
      assert :ok = :sys.resume(store)
    end

    assert {:ok, :created, _record} = SubscriptionStore.put_verified(store, key(), secret(7))
  end

  test "rotates signing secrets for five minutes without extending the grace on ordinary refresh" do
    {store, clock} = store()
    key = key()
    first = secret(7)
    next = secret(11)
    assert {:ok, :created, original} = SubscriptionStore.put_verified(store, key, first)
    assert {:ok, :refreshed, rotated} = SubscriptionStore.put_verified(store, key, next)

    assert {:ok, message} = Message.new(key.id, %{"type" => "gap", "cursor" => nil})

    assert {:ok, signed} = SubscriptionStore.sign(store, original, message)
    assert [_new_signature, _previous_signature] = signatures(signed)

    refute inspect(rotated) =~ first
    refute inspect(rotated) =~ next
    refute inspect(rotated) =~ @url

    advance(clock, 299_999)
    assert {:ok, :refreshed, _record} = SubscriptionStore.put_verified(store, key, next)
    assert {:ok, signed} = SubscriptionStore.sign(store, original, message)
    assert [_new_signature, _previous_signature] = signatures(signed)

    advance(clock, 1)
    assert {:ok, signed} = SubscriptionStore.sign(store, original, message)
    assert [_new_signature] = signatures(signed)
  end

  test "treats expiry as absence and frees capacity for a different key" do
    {store, clock} = store(limit: 1)
    first = key("alice")
    second = key("bob")
    secret = secret(7)

    assert {:ok, :created, original} =
             SubscriptionStore.put_verified(store, first, secret, 60_000)

    assert {:error, :subscription_limit} = SubscriptionStore.put_verified(store, second, secret)

    assert {:ok, :refreshed, _record} =
             SubscriptionStore.put_verified(store, first, secret, 60_000)

    advance(clock, 60_000)
    assert {:ok, message} = Message.new(first.id, %{"type" => "gap", "cursor" => nil})
    assert {:ok, :created, _record} = SubscriptionStore.put_verified(store, second, secret, 0)
    assert :not_found = SubscriptionStore.sign(store, original, message)
    assert :not_found = SubscriptionStore.get(store, first)
    assert :not_found = SubscriptionStore.delete(store, first)

    advance(clock, 60_000)
    assert :not_found = SubscriptionStore.delete(store, second)
    assert {:ok, :created, replacement} = SubscriptionStore.put_verified(store, first, secret)
    assert replacement.key.id == first.id
    assert :not_found = SubscriptionStore.sign(store, original, message)
    assert {:ok, signed} = SubscriptionStore.sign(store, replacement, message)
    assert [_current_secret] = signatures(signed)

    assert {:ok, other_message} = Message.new(second.id, %{"type" => "gap", "cursor" => nil})

    assert {:error, :invalid_subscription_id} =
             SubscriptionStore.sign(store, replacement, other_message)
  end

  test "invalid refresh parameters leave the live lease intact" do
    {store, _clock} = store()
    key = key()
    assert {:ok, :created, live} = SubscriptionStore.put_verified(store, key, secret(7))
    assert {:error, :invalid_secret} = SubscriptionStore.put_verified(store, key, "bad")
    assert {:error, :invalid_ttl} = SubscriptionStore.put_verified(store, key, secret(7), -1)
    assert {:ok, ^live} = SubscriptionStore.get(store, key)
  end

  test "concurrent registrations of the same key consume one slot" do
    {store, _clock} = store(limit: 1)
    key = key()

    outcomes =
      1..8
      |> Task.async_stream(fn _ -> SubscriptionStore.put_verified(store, key, secret(7)) end)
      |> Enum.frequencies_by(fn {:ok, {:ok, action, record}} ->
        assert record.key.id == key.id
        action
      end)

    assert outcomes == %{created: 1, refreshed: 7}

    assert {:error, :subscription_limit} =
             SubscriptionStore.put_verified(store, key("bob"), secret(7))
  end

  defp start_worker(store, record, id) do
    start_supervised!(
      {Worker,
       store: store,
       record: record,
       authorize: fn _key -> :ok end,
       send: fn _, _ -> flunk("a grant without events sent a delivery") end},
      id: id
    )
  end

  defp store(opts \\ []) do
    clock = :atomics.new(1, [])

    time = fn ->
      elapsed = :atomics.get(clock, 1)
      {elapsed, @unix_start + elapsed}
    end

    {start_supervised!({SubscriptionStore, Keyword.put(opts, :clock, time)}), clock}
  end

  defp advance(clock, amount), do: :atomics.add(clock, 1, amount)

  defp signatures(attempt) do
    attempt.headers |> Map.new() |> Map.fetch!("webhook-signature") |> String.split(" ")
  end

  defp sub_binary(value, padding) do
    size = byte_size(value)
    :binary.part(value <> padding, 0, size)
  end

  defp key(principal \\ "alice") do
    {:ok, key} = SubscriptionKey.new(principal, @url, @name)
    key
  end

  defp secret(byte), do: "whsec_" <> Base.encode64(:binary.copy(<<byte>>, 32))
end
