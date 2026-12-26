defmodule Snodo.Extensions.Events.WebhookAdmissionTest do
  use ExUnit.Case, async: true

  alias Snodo.{Context, Error}
  alias Snodo.Extensions.Events.Webhook.{Admission, SubscriptionKey, SubscriptionStore}
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Transport.Context, as: TransportContext

  @url "https://receiver.example/hooks?route=counter"
  @name "counter.changed"
  @arguments %{"region" => "east"}

  setup do
    %{store: start_supervised!({SubscriptionStore, limit: 1})}
  end

  test "admits and refreshes the exact authorized callback", %{store: store} do
    admission = admission(store)

    assert {:ok, :created, created} =
             Admission.subscribe(admission, subscribe(), context("alice"))

    assert created.key.url == @url
    assert created.key.principal == "alice"
    assert created.key.arguments == @arguments

    updated = put_in(subscribe(), ["delivery", "secret"], secret(11))

    assert {:ok, :refreshed, refreshed} =
             Admission.subscribe(admission, updated, context("alice"))

    assert refreshed.key.id == created.key.id
    assert refreshed.lease == created.lease
    assert refreshed.secret == secret(11)
  end

  test "checks callback consent per principal, path, and query without saving a lease", %{
    store: store
  } do
    admission = admission(store)

    for {user, url} <- [
          {"bob", @url},
          {"alice", "https://receiver.example/elsewhere?route=counter"},
          {"alice", "https://receiver.example/hooks?route=other"},
          {"alice", "https://other.example/hooks?route=counter"}
        ] do
      params = put_in(subscribe(), ["delivery", "url"], url)

      assert {:error, %Error{code: -32_027, data: %{"reason" => "challenge_failed"}} = error} =
               Admission.subscribe(admission, params, context(user))

      refute inspect(Error.to_json_rpc(error)) =~ url
      assert :not_found = SubscriptionStore.get(store, key(user, url))
    end

    empty = admission(store, allowlist: [])

    assert {:error, %Error{code: -32_027}} =
             Admission.subscribe(empty, subscribe(), context("alice"))

    assert {:ok, :created, _record} =
             Admission.subscribe(admission, subscribe(), context("alice"))
  end

  test "rejects missing authentication and reauthorizes a refresh before changing the lease", %{
    store: store
  } do
    admission = admission(store)
    spoofed = Map.put(subscribe(), "principal", "alice")
    assert {:error, %Error{code: -32_024}} = Admission.subscribe(admission, spoofed, context(nil))

    assert {:ok, :created, live} = Admission.subscribe(admission, subscribe(), context("alice"))
    restricted = admission(store, authorize: fn _, _, _ -> :forbidden end)

    assert {:error, %Error{code: -32_024}} =
             Admission.subscribe(restricted, subscribe(), context("alice"))

    withdrawn = admission(store, allowlist: [])
    refresh = put_in(subscribe(), ["delivery", "secret"], secret(11))

    assert {:error, %Error{code: -32_027}} =
             Admission.subscribe(withdrawn, refresh, context("alice"))

    assert {:ok, ^live} = SubscriptionStore.get(store, live.key)
  end

  test "unsubscribes only the caller's lease and permits cleanup after access is revoked", %{
    store: store
  } do
    admission = admission(store)
    assert {:ok, :created, live} = Admission.subscribe(admission, subscribe(), context("alice"))

    assert {:error, %Error{code: -32_024}} =
             Admission.unsubscribe(admission, unsubscribe(), context(nil))

    assert {:error, %Error{code: -32_023, data: %{"kind" => "subscription"}}} =
             Admission.unsubscribe(admission, unsubscribe(), context("bob"))

    spoofed = Map.put(unsubscribe(), "id", live.key.id)

    assert {:error, %Error{code: -32_602}} =
             Admission.unsubscribe(admission, spoofed, context("bob"))

    assert {:ok, ^live} = SubscriptionStore.get(store, live.key)
    withdrawn = admission(store, allowlist: [], authorize: fn _, _, _ -> :forbidden end)
    assert {:ok, ^live} = Admission.unsubscribe(withdrawn, unsubscribe(), context("alice"))
    assert :not_found = SubscriptionStore.get(store, live.key)
  end

  test "invalid params and resource limits use the Events error codes", %{store: store} do
    second = "https://receiver.example/another"
    admission = admission(store, allowlist: [{"alice", @url}, {"alice", second}])

    for invalid <- [
          Map.put(subscribe(), "id", "sub_observed"),
          Map.put(subscribe(), "ttlMs", -1),
          Map.put(subscribe(), "ttlMs", 0.25),
          Map.put(subscribe(), "arguments", []),
          put_in(subscribe(), ["delivery", "secret"], "invalid"),
          put_in(subscribe(), ["delivery", "mode"], "push"),
          put_in(subscribe(), ["delivery", "url"], "http://receiver.example/hooks")
        ] do
      assert {:error, %Error{code: -32_602}} =
               Admission.subscribe(admission, invalid, context("alice"))
    end

    assert {:ok, :created, _record} =
             Admission.subscribe(admission, subscribe(), context("alice"))

    params = put_in(subscribe(), ["delivery", "url"], second)

    assert {:error, %Error{code: -32_025, data: %{"limit" => "subscriptions"}}} =
             Admission.subscribe(admission, params, context("alice"))
  end

  test "forwards the application's event validation error", %{store: store} do
    error = %Error{
      code: -32_023,
      message: "Unknown event",
      kind: :extension,
      data: %{"kind" => "event"}
    }

    admission = admission(store, authorize: fn _, _, _ -> {:error, error} end)
    assert {:error, ^error} = Admission.subscribe(admission, subscribe(), context("alice"))
    assert :not_found = SubscriptionStore.get(store, key("alice", @url))
  end

  test "rejects unusable callback URLs when building the allowlist", %{store: store} do
    for url <- [
          "http://receiver.example/hooks",
          "https:///hooks",
          @url <> "#fragment",
          "https://receiver.example/" <> String.duplicate("a", 16_384)
        ] do
      assert_raise ArgumentError, "Invalid Events webhook admission options", fn ->
        admission(store, allowlist: [{"alice", url}])
      end
    end
  end

  test "an unavailable store returns a generic internal error", %{store: store} do
    admission = admission(store)

    assert {:ok, :created, _record} =
             Admission.subscribe(admission, subscribe(), context("alice"))

    assert :ok = stop_supervised(SubscriptionStore)
    refute Process.alive?(store)

    assert {:error, %Error{code: -32_603, cause: nil}} =
             Admission.subscribe(admission, subscribe(), context("alice"))

    assert {:error, %Error{code: -32_603, cause: nil}} =
             Admission.unsubscribe(admission, unsubscribe(), context("alice"))
  end

  defp admission(store, opts \\ []) do
    defaults = [
      allowlist: [{"alice", @url}],
      get_principal: fn context -> context.auth && context.auth["sub"] end,
      authorize: fn @name, @arguments, _context -> :ok end
    ]

    Admission.new!(store, Keyword.merge(defaults, opts))
  end

  defp subscribe do
    %{
      "name" => @name,
      "arguments" => @arguments,
      "delivery" => %{"mode" => "webhook", "url" => @url, "secret" => secret(7)}
    }
  end

  defp unsubscribe,
    do: %{"name" => @name, "arguments" => @arguments, "delivery" => %{"url" => @url}}

  defp context(user) do
    %Context{
      protocol: V2026_07_28,
      protocol_version: "2026-07-28",
      transport: %TransportContext{},
      auth: if(user, do: %{"sub" => user})
    }
  end

  defp key(user, url) do
    {:ok, key} = SubscriptionKey.new(user, url, @name, @arguments)
    key
  end

  defp secret(byte), do: "whsec_" <> Base.encode64(:binary.copy(<<byte>>, 32))
end
