defmodule Snodo.OAuth.AuthorizationServer.Store do
  @moduledoc """
  Storage for the authorization server: clients, pending authorization
  requests, and grants (codes, access tokens, refresh tokens).

  Configure a store as `store: {module, arg}`; every callback receives `arg`
  first. `Snodo.OAuth.AuthorizationServer.Store.Memory` keeps everything in
  one process. An application with a database implements this behaviour on
  it, so tokens survive restarts and several nodes share them. Use
  `Snodo.OAuth.AuthorizationServer.Store.ContractTest` to check an adapter
  against the shared ExUnit suite.

  ## Keys

  Requests and grants are keyed by the SHA-256 digest (base64url, no
  padding) of their secret: the request ID, the code, or the token. The
  store never receives a secret, so reading the store does not yield a
  usable token. Clients are keyed by client ID; a confidential client's
  record holds only the digest of its secret.

  ## Atomicity

  Two callbacks must be atomic with respect to concurrent calls on the same
  key:

  - `c:take_request/2` returns a request to exactly one caller and removes it.
  - `c:use_grant/2` marks a code or refresh token used and returns
    `{:ok, grant}` to exactly one caller; every later call returns
    `{:used, grant}` until the grant expires. The server redeems a code and
    rotates a refresh token this way, and treats `{:used, grant}` as replay:
    it revokes the grant's family.

  `c:revoke_family/3` deletes every grant in the family and must make
  `c:put_grant/3` refuse that family, with `{:error, :revoked}`, until the
  given time. This closes the race in which a refresh rotation that already
  passed `c:use_grant/2` stores its new tokens after the family was revoked.

  In SQL, `use_grant` is an `UPDATE ... SET used = true WHERE key = $1 AND
  NOT used` whose affected-row count decides `:ok` or `:used`, and
  `take_request` is a `DELETE ... RETURNING`.

  ## Expiry

  Every request and grant has `expires_at` in Unix seconds, and a client
  from a metadata document has one too. The server checks expiry itself, so
  a store may delete expired records whenever it likes, or never. A used
  grant must be kept until it expires for replay detection to work.
  """

  alias Snodo.OAuth.AuthorizationServer.AuthorizationRequest
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.Grant

  @type t :: {module(), term()}
  @type key :: String.t()

  @doc "Stores `client` under its client ID, replacing any record with that ID."
  @callback put_client(arg :: term(), Client.t()) :: :ok

  @doc "Fetches a client by client ID."
  @callback get_client(arg :: term(), client_id :: String.t()) :: {:ok, Client.t()} | :error

  @doc "Stores a pending authorization request."
  @callback put_request(arg :: term(), key(), AuthorizationRequest.t()) :: :ok

  @doc "Removes and returns a pending authorization request. Atomic."
  @callback take_request(arg :: term(), key()) :: {:ok, AuthorizationRequest.t()} | :error

  @doc """
  Stores a grant, or refuses with `{:error, :revoked}` when its family was
  revoked and the revocation has not lapsed.
  """
  @callback put_grant(arg :: term(), key(), Grant.t()) :: :ok | {:error, :revoked}

  @doc "Fetches a grant whether or not it was used."
  @callback get_grant(arg :: term(), key()) :: {:ok, Grant.t()} | :error

  @doc """
  Marks a grant used. Returns `{:ok, grant}` to the first caller and
  `{:used, grant}` to every later one. Atomic.
  """
  @callback use_grant(arg :: term(), key()) :: {:ok, Grant.t()} | {:used, Grant.t()} | :error

  @doc "Deletes one grant. Deleting a missing grant is `:ok`."
  @callback delete_grant(arg :: term(), key()) :: :ok

  @doc """
  Deletes every grant whose `family` is `family`, and refuses
  `c:put_grant/3` for that family until `until` (Unix seconds).
  """
  @callback revoke_family(arg :: term(), family :: String.t(), until :: integer()) :: :ok

  @doc false
  @spec put_client(t(), Client.t()) :: :ok
  def put_client({module, arg}, client), do: module.put_client(arg, client)

  @doc false
  @spec get_client(t(), String.t()) :: {:ok, Client.t()} | :error
  def get_client({module, arg}, client_id), do: module.get_client(arg, client_id)

  @doc false
  @spec put_request(t(), key(), AuthorizationRequest.t()) :: :ok
  def put_request({module, arg}, key, request), do: module.put_request(arg, key, request)

  @doc false
  @spec take_request(t(), key()) :: {:ok, AuthorizationRequest.t()} | :error
  def take_request({module, arg}, key), do: module.take_request(arg, key)

  @doc false
  @spec put_grant(t(), key(), Grant.t()) :: :ok | {:error, :revoked}
  def put_grant({module, arg}, key, grant), do: module.put_grant(arg, key, grant)

  @doc false
  @spec get_grant(t(), key()) :: {:ok, Grant.t()} | :error
  def get_grant({module, arg}, key), do: module.get_grant(arg, key)

  @doc false
  @spec use_grant(t(), key()) :: {:ok, Grant.t()} | {:used, Grant.t()} | :error
  def use_grant({module, arg}, key), do: module.use_grant(arg, key)

  @doc false
  @spec delete_grant(t(), key()) :: :ok
  def delete_grant({module, arg}, key), do: module.delete_grant(arg, key)

  @doc false
  @spec revoke_family(t(), String.t(), integer()) :: :ok
  def revoke_family({module, arg}, family, until), do: module.revoke_family(arg, family, until)
end
