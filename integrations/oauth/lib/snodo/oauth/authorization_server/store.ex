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

  - `c:register_client/3` counts and inserts dynamic clients atomically.
    In SQL, serialize these registrations per store so concurrent inserts
    cannot admit more clients than the configured capacity.
  - `c:approve_request/5` consumes a validated pending request and stores
    its authorization code in one transaction. Serialize with `c:take_request/2`
    so only one decision is recorded.
  - `c:take_request/2` returns a request to exactly one caller and removes it.
  - `c:exchange_grant/5` marks a code or refresh token used and inserts all
    resulting grants in one operation. A failed exchange rolls back both
    changes. Only one concurrent exchange can succeed for the same grant.
    The server treats `:used` as replay and revokes the grant's family.

  `c:revoke_family/3` deletes every grant in the family and must serialize
  with exchanges and `c:put_grant/3` for that family. Until the given time
  the revocation prevents insertion of further grants for the family.

  In SQL, use a transaction for the exchange. Check the source row and
  revocation, mark the source used, and insert every replacement before
  committing. Serialize with revocation for the same family, for example
  with a shared lock on the family record. Use a unique constraint on grant
  keys. Implement `take_request` with `DELETE ... RETURNING` where available.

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
  @type lookup_result :: {:ok, Grant.t()} | :error | {:error, :unavailable}
  @type registration_result :: :ok | {:error, :capacity | :unavailable}
  @type replacement :: {key(), Grant.t()}
  @type approval_result :: :ok | {:error, :unknown_request | :expired | :unavailable}
  @type exchange_result :: :ok | :used | :error | {:error, :revoked | :unavailable}

  @doc "Stores `client` under its client ID, replacing any record with that ID."
  @callback put_client(arg :: term(), Client.t()) :: :ok

  @doc """
  Inserts a new `:registration` client if fewer than `limit` clients in
  the store have that source. Atomic. Configured clients and cached
  metadata documents do not count toward the limit.

  Returns `{:error, :capacity}` at the limit and `{:error, :unavailable}`
  if the store cannot insert the record, including a duplicate client ID.
  Either error leaves all records intact.
  """
  @callback register_client(arg :: term(), Client.t(), limit :: pos_integer()) ::
              registration_result()

  @doc "Fetches a client by client ID."
  @callback get_client(arg :: term(), client_id :: String.t()) :: {:ok, Client.t()} | :error

  @doc "Stores a pending authorization request."
  @callback put_request(arg :: term(), key(), AuthorizationRequest.t()) :: :ok

  @doc """
  Fetches a pending request for validation. Returns `:error` if the request
  is missing or `{:error, :unavailable}` on a storage failure.
  """
  @callback get_request(arg :: term(), key()) ::
              {:ok, AuthorizationRequest.t()} | :error | {:error, :unavailable}

  @doc """
  Atomically removes the validated request and inserts its authorization code.

  Return `{:error, :unknown_request}` if the pending request is gone or has
  changed, or `{:error, :expired}` if it expires at or before `now` in Unix
  seconds. Return `{:error, :unavailable}` if the new code key already exists
  or the transaction cannot commit. Every error preserves the pending
  request and grants as they were.
  """
  @callback approve_request(
              arg :: term(),
              key(),
              AuthorizationRequest.t(),
              replacement(),
              integer()
            ) :: approval_result()

  @doc "Removes and returns a pending authorization request. Atomic."
  @callback take_request(arg :: term(), key()) :: {:ok, AuthorizationRequest.t()} | :error

  @doc """
  Stores a grant, or refuses with `{:error, :revoked}` when its family was
  revoked and the revocation has not lapsed.
  """
  @callback put_grant(arg :: term(), key(), Grant.t()) :: :ok | {:error, :revoked}

  @doc """
  Fetches a grant whether or not it was used. Returns `:error` for a
  missing grant and `{:error, :unavailable}` when the read fails.
  """
  @callback get_grant(arg :: term(), key()) :: lookup_result()

  @doc """
  Atomically exchanges an unused code or refresh token for its replacements.
  Each replacement is a new access or refresh grant in the same family.

  - `:ok` commits the used marker and every replacement.
  - `:used` means the expected grant is live at `now` and already used.
  - `:error` means the grant is missing, expired at `now`, or differs from
    the record the server validated.
  - `{:error, :revoked}` means a family revocation prevents the exchange.
  - `{:error, :unavailable}` means the exchange rolled back, for example
    because a replacement key already exists or a write failed.

  Every result other than `:ok` leaves the grants as they were. Check
  expiry against the supplied server time in Unix seconds.
  """
  @callback exchange_grant(
              arg :: term(),
              key(),
              Grant.t(),
              nonempty_list(replacement()),
              integer()
            ) ::
              exchange_result()

  @doc "Deletes one grant. Deleting a missing grant is `:ok`."
  @callback delete_grant(arg :: term(), key()) :: :ok

  @doc """
  Deletes every grant whose `family` is `family`. Until `until` (Unix
  seconds), the store refuses new grants for that family.
  """
  @callback revoke_family(arg :: term(), family :: String.t(), until :: integer()) :: :ok

  @doc false
  @spec put_client(t(), Client.t()) :: :ok
  def put_client({module, arg}, client), do: module.put_client(arg, client)

  @doc false
  @spec register_client(t(), Client.t(), pos_integer()) :: registration_result()
  def register_client({module, arg}, client, limit),
    do: module.register_client(arg, client, limit)

  @doc false
  @spec get_client(t(), String.t()) :: {:ok, Client.t()} | :error
  def get_client({module, arg}, client_id), do: module.get_client(arg, client_id)

  @doc false
  @spec put_request(t(), key(), AuthorizationRequest.t()) :: :ok
  def put_request({module, arg}, key, request), do: module.put_request(arg, key, request)

  @doc false
  @spec get_request(t(), key()) ::
          {:ok, AuthorizationRequest.t()} | :error | {:error, :unavailable}
  def get_request({module, arg}, key), do: module.get_request(arg, key)

  @doc false
  @spec approve_request(t(), key(), AuthorizationRequest.t(), replacement(), integer()) ::
          approval_result()
  def approve_request({module, arg}, key, expected, replacement, now),
    do: module.approve_request(arg, key, expected, replacement, now)

  @doc false
  @spec take_request(t(), key()) :: {:ok, AuthorizationRequest.t()} | :error
  def take_request({module, arg}, key), do: module.take_request(arg, key)

  @doc false
  @spec put_grant(t(), key(), Grant.t()) :: :ok | {:error, :revoked}
  def put_grant({module, arg}, key, grant), do: module.put_grant(arg, key, grant)

  @doc false
  @spec get_grant(t(), key()) :: lookup_result()
  def get_grant({module, arg}, key), do: module.get_grant(arg, key)

  @doc false
  @spec exchange_grant(t(), key(), Grant.t(), nonempty_list(replacement()), integer()) ::
          exchange_result()
  def exchange_grant({module, arg}, key, expected, replacements, now),
    do: module.exchange_grant(arg, key, expected, replacements, now)

  @doc false
  @spec delete_grant(t(), key()) :: :ok
  def delete_grant({module, arg}, key), do: module.delete_grant(arg, key)

  @doc false
  @spec revoke_family(t(), String.t(), integer()) :: :ok
  def revoke_family({module, arg}, family, until), do: module.revoke_family(arg, family, until)
end
