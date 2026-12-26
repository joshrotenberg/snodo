defmodule Snodo.Extensions.Events.Webhook.Message do
  @moduledoc """
  Builds signed POST bodies and headers for SEP-3415 webhook delivery.

  Create one message for a subscription and event or control envelope. The
  message owns its encoded JSON bytes and generated webhook ID. Sign the same
  message for each attempt so the ID and bytes stay stable while the timestamp
  and signature are regenerated. Send the returned body bytes as supplied.

  The sender chooses the callback endpoint and manages connection policy,
  verification, retries, and secret rotation.
  """

  alias Snodo.Extensions.Events.Occurrence
  alias Snodo.JSONValue
  alias Snodo.Schema.Validator.Basic

  @max_body_bytes 256 * 1024

  @derive {Inspect, only: [:id, :subscription_id]}
  @enforce_keys [:id, :subscription_id, :body]
  defstruct [:id, :subscription_id, :body]

  @type t :: %__MODULE__{id: String.t(), subscription_id: String.t(), body: binary()}
  @type attempt :: %{
          method: :post,
          headers: [{String.t(), String.t()}],
          body: binary()
        }

  @doc """
  Creates a message from an occurrence, verification, gap, or termination body.

  The subscription ID must be a nonempty visible ASCII header value. The body
  must be a valid UTF-8 JSON object. The builder measures the 256 KiB body
  limit after encoding. It preserves the supplied cursor, which the sender
  computes from its delivery acknowledgements and abandoned attempts.
  """
  @spec new(String.t(), map()) ::
          {:ok, t()} | {:error, :invalid_subscription_id | :invalid_payload | :payload_too_large}
  def new(subscription_id, payload) do
    with :ok <- validate_subscription_id(subscription_id),
         {:ok, prefix} <- validate_payload(payload),
         {:ok, body} <- encode(payload) do
      {:ok, %__MODULE__{id: message_id(prefix), subscription_id: subscription_id, body: body}}
    end
  rescue
    _invalid in [ArgumentError, FunctionClauseError] -> {:error, :invalid_payload}
    _too_large in SystemLimitError -> {:error, :payload_too_large}
  end

  @doc """
  Signs a POST attempt with a Standard Webhooks secret.

  The secret is `whsec_` followed by base64 encoding of 24 to 64 bytes.
  Set `:previous_secret` to sign with both secrets during a rotation.
  `:timestamp` defaults to the current Unix time in seconds.
  """
  @spec sign(t(), String.t(), keyword()) ::
          {:ok, attempt()} | {:error, :invalid_secret | :invalid_timestamp}
  def sign(%__MODULE__{} = message, secret, opts \\ []) do
    timestamp = Keyword.get_lazy(opts, :timestamp, fn -> System.system_time(:second) end)

    with :ok <- validate_timestamp(timestamp),
         {:ok, key} <- decode_secret(secret),
         {:ok, keys} <- signing_keys(key, Keyword.get(opts, :previous_secret)) do
      timestamp = Integer.to_string(timestamp)

      headers = [
        {"content-type", "application/json"},
        {"x-mcp-subscription-id", message.subscription_id},
        {"webhook-id", message.id},
        {"webhook-timestamp", timestamp},
        {"webhook-signature", signature(message, timestamp, keys)}
      ]

      {:ok, %{method: :post, headers: headers, body: message.body}}
    end
  end

  @doc false
  @spec valid_secret?(term()) :: boolean()
  def valid_secret?(secret), do: match?({:ok, _key}, decode_secret(secret))

  defp validate_subscription_id(id) when is_binary(id) do
    if Regex.match?(~r/\A[!-~]+\z/, id), do: :ok, else: {:error, :invalid_subscription_id}
  end

  defp validate_subscription_id(_id), do: {:error, :invalid_subscription_id}

  defp validate_payload(%{"type" => "verification", "challenge" => challenge})
       when is_binary(challenge) and byte_size(challenge) > 0,
       do: {:ok, "msg_verification_"}

  defp validate_payload(%{"type" => "gap"} = payload) do
    if valid_cursor?(payload), do: {:ok, "msg_gap_"}, else: {:error, :invalid_payload}
  end

  defp validate_payload(%{
         "type" => "terminated",
         "error" => %{"code" => code, "message" => message} = error
       })
       when is_integer(code) and is_binary(message) do
    if is_map(Map.get(error, "data", %{})),
      do: {:ok, "msg_terminated_"},
      else: {:error, :invalid_payload}
  end

  defp validate_payload(%{"name" => name} = event)
       when is_binary(name) and byte_size(name) > 0 and not is_map_key(event, "type") do
    with true <- valid_cursor?(event),
         {:ok, _time} <- Occurrence.validate(event, %{"type" => "object"}, Basic) do
      {:ok, "msg_"}
    else
      _invalid -> {:error, :invalid_payload}
    end
  end

  defp validate_payload(_payload), do: {:error, :invalid_payload}

  defp valid_cursor?(payload) do
    cursor = Map.get(payload, "cursor")
    is_nil(cursor) or is_binary(cursor)
  end

  defp encode(payload) do
    if JSONValue.valid_utf8?(payload) do
      encoded = JSON.encode_to_iodata!(payload)

      if IO.iodata_length(encoded) <= @max_body_bytes,
        do: {:ok, IO.iodata_to_binary(encoded)},
        else: {:error, :payload_too_large}
    else
      {:error, :invalid_payload}
    end
  end

  defp message_id(prefix),
    do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp validate_timestamp(timestamp) when is_integer(timestamp) and timestamp >= 0, do: :ok
  defp validate_timestamp(_timestamp), do: {:error, :invalid_timestamp}

  defp decode_secret("whsec_" <> encoded) when byte_size(encoded) in 32..88 do
    case Base.decode64(encoded) do
      {:ok, key} when byte_size(key) in 24..64 -> {:ok, key}
      _invalid -> {:error, :invalid_secret}
    end
  end

  defp decode_secret(_secret), do: {:error, :invalid_secret}

  defp signing_keys(key, nil), do: {:ok, [key]}

  defp signing_keys(key, previous_secret) do
    with {:ok, previous} <- decode_secret(previous_secret), do: {:ok, Enum.uniq([key, previous])}
  end

  defp signature(message, timestamp, keys) do
    signed = [message.id, ".", timestamp, ".", message.body]

    Enum.map_join(keys, " ", fn key ->
      "v1," <> Base.encode64(:crypto.mac(:hmac, :sha256, key, signed))
    end)
  end
end
