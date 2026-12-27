defmodule Snodo.Extensions.Events.Webhook.SubscriptionKey do
  @moduledoc """
  Identifies a webhook subscription within an authenticated principal.

  Build the key from the trusted principal and the exact callback URL, event
  name, and arguments. The ID is a stable routing handle. Lookups and
  deletion take a key derived from an authorized principal.
  """

  alias Snodo.JSONValue

  @max_key_bytes 16 * 1024
  @max_safe_number 9_007_199_254_740_991

  @derive {Inspect, only: [:id]}
  @enforce_keys [:id, :principal, :url, :name, :arguments]
  defstruct [:id, :principal, :url, :name, :arguments]

  @type t :: %__MODULE__{
          id: String.t(),
          principal: String.t(),
          url: String.t(),
          name: String.t(),
          arguments: map()
        }

  @doc """
  Builds a key from a nonempty authenticated principal and event name,
  an absolute HTTPS URL, and a JSON object.

  The URL must have a host and no user information or fragment. The exact
  URL string is retained. The encoded key is limited to 16 KiB. Numbers
  must be within the interoperable JSON range from -(2^53 - 1) to 2^53 - 1.
  Identity compares decoded JSON values. Fractional literals that decode to
  the same IEEE 754 binary64 number share an identity.
  The caller supplies the principal from its authentication context and
  verifies the endpoint before admitting the subscription.
  """
  @spec new(String.t(), String.t(), String.t(), map()) ::
          {:ok, t()} | {:error, :invalid_key | :key_too_large}
  def new(principal, url, name, arguments \\ %{}) do
    with true <- valid_text?(principal) and valid_text?(name) and valid_endpoint?(url),
         true <- is_map(arguments) and JSONValue.valid_utf8?(arguments),
         {:ok, id} <- derive_id([principal, url, name, arguments]) do
      key = %__MODULE__{
        id: id,
        principal: :binary.copy(principal),
        url: :binary.copy(url),
        name: :binary.copy(name),
        arguments: copy_strings(arguments)
      }

      {:ok, key}
    else
      false -> {:error, :invalid_key}
      {:error, _reason} = error -> error
    end
  rescue
    _invalid in [ArgumentError, FunctionClauseError] -> {:error, :invalid_key}
    _too_large in SystemLimitError -> {:error, :key_too_large}
  end

  @doc false
  @spec valid_scope?(term(), term()) :: boolean()
  def valid_scope?(principal, url) do
    # A one-byte event name and empty arguments give the smallest possible key.
    valid_text?(principal) and valid_endpoint?(url) and
      IO.iodata_length(canonical([principal, url, "a", %{}])) <= @max_key_bytes
  end

  defp valid_text?(value),
    do: is_binary(value) and byte_size(value) > 0 and String.valid?(value)

  defp valid_endpoint?(url) do
    with true <- valid_text?(url),
         {:ok, %URI{scheme: "https", host: host, port: port, userinfo: nil, fragment: nil}} <-
           URI.new(url) do
      valid_text?(host) and port in 1..65_535
    else
      _invalid -> false
    end
  end

  defp derive_id(key) do
    encoded = canonical(key)

    if IO.iodata_length(encoded) <= @max_key_bytes do
      hash = :crypto.hash(:sha256, encoded)
      {:ok, "sub_" <> Base.url_encode64(hash, padding: false)}
    else
      {:error, :key_too_large}
    end
  end

  defp canonical(value) when is_map(value) do
    entries =
      value
      |> Enum.sort_by(fn {key, _nested} -> key end)
      |> Enum.map(fn {key, nested} -> [JSON.encode!(key), ":", canonical(nested)] end)

    ["{", Enum.intersperse(entries, ","), "}"]
  end

  defp canonical(value) when is_list(value),
    do: ["[", value |> Enum.map(&canonical/1) |> Enum.intersperse(","), "]"]

  defp canonical(value) when is_number(value) and abs(value) > @max_safe_number,
    do: raise(ArgumentError, "number outside the interoperable JSON range")

  defp canonical(value) when is_float(value) do
    integer = trunc(value)
    JSON.encode!(if value == integer, do: integer, else: value)
  end

  defp canonical(value), do: JSON.encode!(value)

  # Decoded strings can point into the entire request body.
  defp copy_strings(value) when is_binary(value), do: :binary.copy(value)
  defp copy_strings(value) when is_list(value), do: Enum.map(value, &copy_strings/1)

  defp copy_strings(value) when is_map(value),
    do: Map.new(value, fn {key, nested} -> {:binary.copy(key), copy_strings(nested)} end)

  defp copy_strings(value), do: value
end
