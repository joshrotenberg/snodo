defmodule Snodo.Extensions.Events.WebhookDeliveryTest do
  use ExUnit.Case, async: true

  alias Snodo.Context
  alias Snodo.Extensions.Events.Webhook.{Admission, Delivery, Message, SubscriptionStore}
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
