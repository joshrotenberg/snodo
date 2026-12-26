defmodule Snodo.Extensions.Events.WebhookMessageTest do
  use ExUnit.Case, async: true

  alias Snodo.Extensions.Events.Webhook.Message

  @subscription "sub_saved"
  @timestamp 1_767_000_000

  test "the original bytes and message ID survive retries" do
    occurrence = occurrence()
    assert {:ok, message} = Message.new(@subscription, occurrence)
    assert %{"data" => %{"region" => "Région 1"}} = JSON.decode!(message.body)

    key = :binary.copy(<<7>>, 32)

    assert {:ok, first} = Message.sign(message, secret(key), timestamp: @timestamp)
    assert {:ok, retry} = Message.sign(message, secret(key), timestamp: @timestamp + 1)

    assert first.method == :post
    assert first.body == message.body
    assert retry.body == first.body

    first_headers = Map.new(first.headers)
    retry_headers = Map.new(retry.headers)

    assert first_headers == %{
             "content-type" => "application/json",
             "x-mcp-subscription-id" => @subscription,
             "webhook-id" => message.id,
             "webhook-timestamp" => Integer.to_string(@timestamp),
             "webhook-signature" => signature(message, @timestamp, key)
           }

    assert retry_headers["webhook-id"] == first_headers["webhook-id"]
    assert retry_headers["webhook-timestamp"] == Integer.to_string(@timestamp + 1)
    assert retry_headers["webhook-signature"] == signature(message, @timestamp + 1, key)
    refute retry_headers["webhook-signature"] == first_headers["webhook-signature"]

    assert {:ok, other} = Message.new(@subscription, occurrence)
    refute message.id == other.id
    refute message.id =~ occurrence["eventId"]
    assert message.id =~ ~r/\Amsg_[A-Za-z0-9_-]+\z/
  end

  test "control messages use their discriminator in the generated ID" do
    controls = [
      %{"type" => "verification", "challenge" => "example-nonce"},
      %{"type" => "gap", "cursor" => nil},
      %{
        "type" => "terminated",
        "error" => %{
          "code" => -32_024,
          "message" => "Access revoked",
          "data" => %{"reason" => "revoked"}
        }
      }
    ]

    for %{"type" => type} = payload <- controls do
      assert {:ok, message} = Message.new(@subscription, payload)
      assert String.starts_with?(message.id, "msg_#{type}_")
      assert JSON.decode!(message.body) == payload
    end
  end

  test "rotation includes both validated keys in one attempt" do
    old = :binary.copy(<<11>>, 24)
    current = :binary.copy(<<18>>, 64)
    assert {:ok, message} = Message.new(@subscription, %{"type" => "gap", "cursor" => "new"})

    assert {:ok, attempt} =
             Message.sign(message, secret(current),
               timestamp: @timestamp,
               previous_secret: secret(old)
             )

    headers = Map.new(attempt.headers)

    assert headers["webhook-signature"] ==
             signature(message, @timestamp, current) <> " " <> signature(message, @timestamp, old)

    assert {:error, :invalid_secret} =
             Message.sign(message, secret(current), previous_secret: "whsec_not-base64")
  end

  test "rejects invalid Standard Webhooks secrets and timestamps" do
    assert {:ok, message} = Message.new(@subscription, occurrence())
    valid = secret(:binary.copy(<<1>>, 32))

    for invalid <- [
          Base.encode64(:binary.copy(<<1>>, 32)),
          secret(:binary.copy(<<1>>, 23)),
          secret(:binary.copy(<<1>>, 65)),
          "whsec_in valid",
          "whsec_"
        ] do
      assert {:error, :invalid_secret} = Message.sign(message, invalid)
    end

    assert {:error, :invalid_timestamp} = Message.sign(message, valid, timestamp: -1)
    assert {:error, :invalid_timestamp} = Message.sign(message, valid, timestamp: "42")
  end

  test "rejects malformed subscription IDs and protocol bodies" do
    assert {:error, :invalid_subscription_id} = Message.new("sub\r\ninvalid", occurrence())
    assert {:error, :invalid_subscription_id} = Message.new("", occurrence())

    for invalid <- [
          %{"type" => "verification", "challenge" => ""},
          %{"type" => "gap", "cursor" => 1},
          %{"type" => "terminated", "error" => %{"code" => "unknown", "message" => "bad"}},
          Map.put(occurrence(), "type", "unknown"),
          Map.put(occurrence(), "data", %{"invalid" => <<255>>}),
          Map.put(occurrence(), "data", %{"list" => [1 | 2]}),
          Map.put(occurrence(), "timestamp", "unparseable")
        ] do
      assert {:error, :invalid_payload} = Message.new(@subscription, invalid)
    end
  end

  test "enforces the encoded body limit and omits the body from inspect" do
    payload = %{"type" => "verification", "challenge" => ""}
    overhead = payload |> JSON.encode!() |> byte_size()
    exact = Map.put(payload, "challenge", String.duplicate("a", 256 * 1024 - overhead))

    assert {:ok, message} = Message.new(@subscription, exact)
    assert byte_size(message.body) == 256 * 1024
    assert inspect(message) =~ @subscription
    refute inspect(message) =~ "challenge"

    assert {:error, :payload_too_large} =
             Message.new(@subscription, Map.update!(exact, "challenge", &(&1 <> "é")))
  end

  defp occurrence do
    %{
      "eventId" => "upstream-counter",
      "name" => "counter.changed",
      "timestamp" => "2026-12-26T22:00:00Z",
      "data" => %{"region" => "Région 1"},
      "cursor" => "after"
    }
  end

  defp secret(key), do: "whsec_" <> Base.encode64(key)

  defp signature(message, timestamp, key) do
    content = Enum.join([message.id, Integer.to_string(timestamp), message.body], ".")
    "v1," <> Base.encode64(:crypto.mac(:hmac, :sha256, key, content))
  end
end
