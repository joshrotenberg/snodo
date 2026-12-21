defmodule Snodo.OAuth.AuthorizationServer.AuthorizationRequest do
  @moduledoc """
  A validated authorization request waiting for the application's decision.

  `Snodo.OAuth.AuthorizationServer.Plug` builds one when a client's
  `/authorize` request passes validation, stores it, and passes it to the
  application's `:consent` callback. The application shows the resource
  owner who is asking (`:client_name`, `:client_id`, and the host of
  `:redirect_uri`) and for what (`:scopes`), then calls
  `Snodo.OAuth.AuthorizationServer.approve/4` or
  `Snodo.OAuth.AuthorizationServer.deny/4` with the request or its `:id`.

  `:id` is a secret: it identifies the request in the application's consent
  form and is set only on the struct the callback receives. The store keeps
  the request under the SHA-256 digest of the ID, with `:id` set to `nil`.

  | Field | Meaning |
  |---|---|
  | `:id` | The request ID to put in the consent form |
  | `:client_id`, `:client_name` | The client; `:client_name` is what it registered, or `nil` |
  | `:redirect_uri` | Where the code or error goes |
  | `:scopes` | The scopes requested, after validation and defaults |
  | `:resource` | The canonical resource URI the token will be for |
  | `:state` | The client's `state`, returned in the redirect |
  | `:params` | Every query parameter of the request, for parameters such as `prompt` or `login_hint` |
  | `:code_challenge` | The PKCE `S256` challenge |
  | `:browser_cookie` | The name of this request's browser binding cookie, or `nil` for older requests |
  | `:browser_hash` | The digest of the browser binding cookie |
  | `:created_at`, `:expires_at` | Unix seconds |
  """

  @enforce_keys [
    :client_id,
    :redirect_uri,
    :resource,
    :code_challenge,
    :browser_hash,
    :created_at,
    :expires_at
  ]
  defstruct [
    :id,
    :client_id,
    :client_name,
    :redirect_uri,
    :resource,
    :state,
    :code_challenge,
    :browser_cookie,
    :browser_hash,
    :created_at,
    :expires_at,
    scopes: [],
    params: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          client_id: String.t(),
          client_name: String.t() | nil,
          redirect_uri: String.t(),
          scopes: [String.t()],
          resource: String.t(),
          state: String.t() | nil,
          params: %{optional(String.t()) => String.t()},
          code_challenge: String.t(),
          browser_cookie: String.t() | nil,
          browser_hash: String.t(),
          created_at: integer(),
          expires_at: integer()
        }
end
