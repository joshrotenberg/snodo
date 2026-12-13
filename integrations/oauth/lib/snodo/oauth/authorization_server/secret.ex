defmodule Snodo.OAuth.AuthorizationServer.Secret do
  @moduledoc false
  # Random secrets (codes, tokens, client secrets, request IDs, browser
  # nonces) and the digests the store keys them by. Every secret has at
  # least 128 bits of entropy, so a fast hash is enough: a store leak gives
  # no usable secret, and lookup by digest needs no per-record salt.

  @doc "A fresh secret: `bytes` random bytes, base64url without padding."
  @spec generate(pos_integer()) :: String.t()
  def generate(bytes \\ 32), do: bytes |> :crypto.strong_rand_bytes() |> encode()

  @doc "The store key for `secret`: its SHA-256 digest, base64url without padding."
  @spec hash(String.t()) :: String.t()
  def hash(secret) when is_binary(secret), do: :sha256 |> :crypto.hash(secret) |> encode()

  @doc "Whether `secret` hashes to `digest`, compared in constant time."
  @spec matches?(String.t() | nil, String.t() | nil) :: boolean()
  def matches?(secret, digest) when is_binary(secret) and is_binary(digest),
    do: Plug.Crypto.secure_compare(hash(secret), digest)

  def matches?(_secret, _digest), do: false

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
