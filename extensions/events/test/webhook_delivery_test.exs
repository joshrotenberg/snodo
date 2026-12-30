defmodule Snodo.Extensions.Events.WebhookDeliveryTest do
  use ExUnit.Case, async: true

  alias Snodo.Context

  alias Snodo.Extensions.Events.Webhook.{
    Admission,
    Delivery,
    Message,
    SubscriptionKey,
    SubscriptionStore
  }

  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Transport.Context, as: TransportContext

  @url "https://receiver.example/hooks?route=counter"
  @name "counter.changed"

  setup do
    clock = :atomics.new(1, [])
    time = fn -> {:atomics.get(clock, 1), System.system_time(:millisecond)} end
    store = start_supervised!({SubscriptionStore, clock: time})

    admission =
      Admission.new!(store,
        get_principal: fn context -> context.auth["sub"] end,
        authorize: fn @name, %{}, _context -> :ok end,
        allowlist: [{"alice", @url}]
      )

    assert {:ok, :created, record} = subscribe(admission, secret(7))

    assert {:ok, message} =
             Message.new(record.key.id, %{
               "eventId" => "counter-1",
               "name" => @name,
               "timestamp" => "2026-12-27T00:00:00Z",
               "data" => %{"value" => 1},
               "cursor" => "before"
             })

    %{store: store, record: record, message: message, admission: admission, clock: clock}
  end

  test "sends the same bytes and ID with current secrets on each attempt", fixture do
    %{store: store, record: record, message: message, admission: admission} = fixture
    owner = self()

    authorize = fn key ->
      assert key.principal == "alice"
      assert key.url == @url
      send(owner, :authorized)
      :ok
    end

    sender = fn status ->
      fn url, request ->
        send(owner, {:post, url, request})
        {:ok, status}
      end
    end

    assert {:retry, :http_5xx} =
             Delivery.attempt(store, record, message, authorize: authorize, send: sender.(503))

    assert_receive :authorized
    assert_receive {:post, @url, %{method: :post} = first}
    assert %{"eventId" => "counter-1", "cursor" => "before"} = JSON.decode!(first.body)
    assert [_single] = signatures(first)

    assert {:ok, :refreshed, refreshed} = subscribe(admission, secret(11))
    assert refreshed.lease == record.lease

    assert :acknowledged =
             Delivery.attempt(store, record, message, authorize: authorize, send: sender.(204))

    assert_receive :authorized
    assert_receive {:post, @url, %{method: :post} = retry}
    assert retry.body == first.body
    first_headers = Map.new(first.headers)
    retry_headers = Map.new(retry.headers)
    assert retry_headers["webhook-id"] == first_headers["webhook-id"]

    timestamp = String.to_integer(retry_headers["webhook-timestamp"])

    assert {:ok, expected} =
             Message.sign(message, secret(11), timestamp: timestamp, previous_secret: secret(7))

    assert retry.headers == expected.headers
    assert [_current, _previous] = signatures(retry)
  end

  test "classifies acknowledgements, final abandonments, and retryable responses", %{
    store: store,
    record: record,
    message: message
  } do
    for {response, expected} <- [
          {{:ok, 200}, :acknowledged},
          {{:ok, 299}, :acknowledged},
          {{:ok, 307}, {:retry, :http_4xx}},
          {{:ok, 401}, {:retry, :http_4xx}},
          {{:ok, 410}, {:abandon, :gone}},
          {{:ok, 413}, {:abandon, :payload_too_large}},
          {{:ok, 425}, {:retry, :http_4xx}},
          {{:ok, 503}, {:retry, :http_5xx}},
          {{:error, :connection_refused}, {:retry, :connection_refused}},
          {{:error, :timeout}, {:retry, :timeout}},
          {{:error, :tls_error}, {:retry, :tls_error}},
          {{:ok, 103}, {:error, :invalid_sender_response}},
          {{:ok, 600}, {:error, :invalid_sender_response}},
          {{:error, "unexpected sender details"}, {:error, :invalid_sender_response}}
        ] do
      assert ^expected =
               Delivery.attempt(store, record, message,
                 authorize: fn _ -> :ok end,
                 send: fn @url, _ -> response end
               )
    end
  end

  test "blocks revoked access and mismatched messages before calling the sender", %{
    store: store,
    record: record,
    message: message
  } do
    sender = fn _, _ -> flunk("sender called for an ineligible delivery") end

    assert {:error, :forbidden} =
             Delivery.attempt(store, record, message,
               authorize: fn _ -> :forbidden end,
               send: sender
             )

    assert {:error, :invalid_authorization} =
             Delivery.attempt(store, record, message, authorize: fn _ -> true end, send: sender)

    assert {:ok, other} = Message.new("sub_other", %{"type" => "gap"})

    assert {:error, :invalid_message} =
             Delivery.attempt(store, record, other, authorize: fn _ -> :ok end, send: sender)
  end

  test "sender exceptions and exits return a sanitized retry outcome", %{
    store: store,
    record: record,
    message: message
  } do
    for sender <- [
          fn _, _ -> raise "unexpected HTTP client exception" end,
          fn _, _ -> exit({:timeout, "unexpected HTTP client call details"}) end
        ] do
      assert {:retry, :connection_refused} =
               Delivery.attempt(store, record, message,
                 authorize: fn _ -> :ok end,
                 send: sender
               )
    end
  end

  test "blocks expired and replaced leases without sending", fixture do
    %{store: store, record: record, message: message, admission: admission, clock: clock} =
      fixture

    :atomics.put(clock, 1, 60_000)
    sender = fn _, _ -> flunk("sender called for an inactive lease") end
    opts = [authorize: fn _ -> :ok end, send: sender]

    assert {:error, :inactive_subscription} = Delivery.attempt(store, record, message, opts)
    assert {:ok, :created, replacement} = subscribe(admission, secret(11))
    assert replacement.key.id == record.key.id
    assert {:error, :inactive_subscription} = Delivery.attempt(store, record, message, opts)
  end

  test "event retirement claims the exact lease and signs with committed secrets", fixture do
    %{store: store, record: record, admission: admission} = fixture
    assert {:ok, :refreshed, _renewal} = subscribe(admission, secret(11))
    caller = self()

    authorize = fn key ->
      assert key == record.key
      assert :not_found = SubscriptionStore.get(store, key)
      :ok
    end

    sender = fn @url, attempt ->
      send(caller, {:notice, attempt})
      {:ok, 503}
    end

    assert {:error, :event_open} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    refute_received {:notice, _attempt}
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    assert_receive {:notice, attempt}
    headers = Map.new(attempt.headers)
    assert headers["x-mcp-subscription-id"] == record.key.id

    assert %{
             "type" => "terminated",
             "error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}
           } =
             JSON.decode!(attempt.body)

    message = %Message{
      id: headers["webhook-id"],
      subscription_id: record.key.id,
      body: attempt.body
    }

    assert {:ok, ^attempt} =
             Message.sign(message, secret(11),
               previous_secret: secret(7),
               timestamp: String.to_integer(headers["webhook-timestamp"])
             )

    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    assert {:ok, :created, replacement} = subscribe(admission, secret(15))
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:error, :inactive_subscription} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    assert {:ok, ^replacement} = SubscriptionStore.get(store, replacement.key)
    refute_received {:notice, _attempt}

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, replacement.key, authorize: authorize, send: sender)

    assert_receive {:notice, _attempt}
  end

  test "event retirement preserves receiver consent through authorization errors", fixture do
    %{store: store, record: original, admission: admission} = fixture

    for {record, authorize, outcome} <- [
          {original, fn _key -> :forbidden end, :forbidden},
          {:replacement, fn _key -> raise "receiver consent lookup failed" end,
           :invalid_authorization}
        ] do
      record =
        case record do
          :replacement ->
            assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
            assert {:ok, :created, current} = subscribe(admission, secret(15))
            current

          original ->
            original
        end

      assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

      assert {:ok, {:error, ^outcome}} =
               Delivery.retire_event(store, record,
                 authorize: authorize,
                 send: fn _, _ -> flunk("notice sent without receiver consent") end
               )

      assert :not_found = SubscriptionStore.get(store, record.key)
    end
  end

  test "retirement authorizes the stored key and contains a sender throw", %{store: store} do
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, %{"value" => 1})
    assert {:ok, lookup} = SubscriptionKey.new("alice", @url, @name, %{"value" => 1.0})
    assert lookup.id == key.id
    assert {:ok, :created, _record} = SubscriptionStore.put_verified(store, key, secret(7), nil)
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    observer = self()

    assert {:ok, {:error, :invalid_sender_response}} =
             Delivery.retire_event(store, lookup,
               authorize: fn ^key -> :ok end,
               send: fn @url, _attempt ->
                 send(observer, :notice_attempted)
                 throw("unexpected response")
               end
             )

    assert_received :notice_attempted
    assert :not_found = SubscriptionStore.get(store, key)
  end

  test "event retirement cancels a first activation before its grant is committed", %{
    store: store
  } do
    assert {:ok, key} = SubscriptionKey.new("alice", @url, "new.changed")
    assert {:ok, nil, pending} = SubscriptionStore.reserve(store, key, secret(7), nil)
    assert :ok = SubscriptionStore.set_event_admission(store, key.name, :closed)

    assert {:ok, :no_notice} =
             Delivery.retire_event(store, pending,
               authorize: fn _key -> flunk("uncommitted grant attempted authorization") end,
               send: fn _, _ -> flunk("uncommitted grant sent a notice") end
             )

    assert :not_found = SubscriptionStore.get(store, key)
  end

  test "a timed out retirement queued at the store cannot remove the lease later", %{
    store: store,
    record: record
  } do
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    :ok = :sys.suspend(store)

    try do
      assert {:error, :store_unavailable} =
               Delivery.retire_event(store, record,
                 authorize: fn _key -> flunk("uncommitted retirement attempted authorization") end,
                 send: fn _, _ -> flunk("uncommitted retirement sent a notice") end
               )
    after
      :ok = :sys.resume(store)
    end

    assert {:ok, ^record} = SubscriptionStore.get(store, record.key)
  end

  test "reports store unavailability without sending", %{
    store: store,
    record: record,
    message: message
  } do
    assert :ok = stop_supervised(SubscriptionStore)

    assert {:error, :store_unavailable} =
             Delivery.attempt(store, record, message,
               authorize: fn _ -> :ok end,
               send: fn _, _ -> flunk("sender called while the store is unavailable") end
             )
  end

  defp subscribe(admission, secret) do
    params = %{
      "name" => @name,
      "ttlMs" => 60_000,
      "delivery" => %{"mode" => "webhook", "url" => @url, "secret" => secret}
    }

    context = %Context{
      protocol: V2026_07_28,
      protocol_version: "2026-07-28",
      transport: %TransportContext{},
      auth: %{"sub" => "alice"}
    }

    Admission.subscribe(admission, params, context)
  end

  defp signatures(attempt) do
    attempt.headers |> Map.new() |> Map.fetch!("webhook-signature") |> String.split(" ")
  end

  defp secret(byte), do: "whsec_" <> Base.encode64(:binary.copy(<<byte>>, 32))
end
