defmodule Snodo.OAuth.AuthorizationServer.Grant do
  @moduledoc """
  An authorization code, access token, or refresh token, as the store keeps it.

  The store receives a grant with the SHA-256 digest of the secret as its key
  and never sees the secret itself. Every field is a string, an integer, an
  atom from a fixed set, a list of strings, or a map with string keys, so a
  SQL store can keep a grant as columns or as one JSON value.

  | Field | Meaning |
  |---|---|
  | `:type` | `:code`, `:access`, or `:refresh` |
  | `:family` | The ID shared by a code and every token issued from it, directly or by refresh; revoking the family revokes them all |
  | `:client_id` | The client the grant was issued to |
  | `:subject` | The resource owner, as the application named it in `Snodo.OAuth.AuthorizationServer.approve/4` |
  | `:scopes` | Granted scopes |
  | `:resource` | The canonical resource URI the grant is for (RFC 8707), the token's `aud` |
  | `:claims` | Extra claims the application attached when it approved, string keys |
  | `:issued_at`, `:expires_at` | Unix seconds |
  | `:redirect_uri`, `:code_challenge` | Codes only: the values the token request must match |
  """

  @enforce_keys [
    :type,
    :family,
    :client_id,
    :subject,
    :scopes,
    :resource,
    :issued_at,
    :expires_at
  ]
  defstruct [
    :type,
    :family,
    :client_id,
    :subject,
    :resource,
    :issued_at,
    :expires_at,
    :redirect_uri,
    :code_challenge,
    scopes: [],
    claims: %{}
  ]

  @type type :: :code | :access | :refresh

  @type t :: %__MODULE__{
          type: type(),
          family: String.t(),
          client_id: String.t(),
          subject: String.t(),
          scopes: [String.t()],
          resource: String.t(),
          claims: %{optional(String.t()) => term()},
          issued_at: integer(),
          expires_at: integer(),
          redirect_uri: String.t() | nil,
          code_challenge: String.t() | nil
        }
end
