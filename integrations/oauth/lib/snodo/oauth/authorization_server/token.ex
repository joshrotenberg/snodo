defmodule Snodo.OAuth.AuthorizationServer.Token do
  @moduledoc false
  # The token endpoint: the authorization_code grant with PKCE, and the
  # refresh_token grant with rotation. A code or refresh token presented a
  # second time revokes its whole family.

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.ClientAuth
  alias Snodo.OAuth.AuthorizationServer.Grant
  alias Snodo.OAuth.AuthorizationServer.HTTP
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store
  alias Snodo.OAuth.Client.PKCE
  alias Snodo.OAuth.ResourceServer

  @code_verifier ~r/\A[A-Za-z0-9\-._~]{43,128}\z/

  @spec call(Conn.t(), AuthorizationServer.t()) :: Conn.t()
  def call(conn, server) do
    with {:ok, pairs, conn} <- HTTP.read_form(conn, server.max_body_bytes),
         {params, []} <- HTTP.params(pairs),
         {:ok, client} <- ClientAuth.authenticate(conn, server, params) do
      grant(conn, server, client, params)
    else
      {:error, description, conn} ->
        HTTP.error(conn, 400, "invalid_request", description)

      {_params, [name | _rest]} ->
        HTTP.error(conn, 400, "invalid_request", "#{name} appears more than once")

      {:error, %Conn{} = conn} ->
        conn
    end
  end

  defp grant(conn, server, client, %{"grant_type" => "authorization_code"} = params),
    do: authorization_code(conn, server, client, params)

  defp grant(conn, server, client, %{"grant_type" => "refresh_token"} = params) do
    if "refresh_token" in client.grant_types,
      do: refresh_token(conn, server, client, params),
      else:
        HTTP.error(
          conn,
          400,
          "unauthorized_client",
          "the client may not use the refresh token grant"
        )
  end

  defp grant(conn, _server, _client, %{"grant_type" => _other}),
    do: HTTP.error(conn, 400, "unsupported_grant_type", nil)

  defp grant(conn, _server, _client, _params),
    do: HTTP.error(conn, 400, "invalid_request", "grant_type is required")

  defp authorization_code(conn, server, client, params) do
    with {:ok, code} <- required(params, "code"),
         {:ok, verifier} <- required(params, "code_verifier"),
         :ok <- verifier_format(verifier),
         {:ok, grant} <- lookup(server, code, :code),
         :ok <- same_client(grant, client),
         :ok <- same_redirect_uri(grant, params["redirect_uri"]),
         :ok <- pkce(grant, verifier),
         :ok <- same_resource(grant, params["resource"]),
         :ok <- consume(server, code, :code) do
      issue(conn, server, client, grant, grant.scopes)
    else
      {:error, code, description} -> HTTP.error(conn, 400, code, description)
    end
  end

  defp refresh_token(conn, server, client, params) do
    with {:ok, token} <- required(params, "refresh_token"),
         {:ok, grant} <- lookup(server, token, :refresh),
         :ok <- same_client(grant, client),
         :ok <- same_resource(grant, params["resource"]),
         {:ok, scopes} <- narrowed_scopes(grant, params["scope"]),
         :ok <- consume(server, token, :refresh) do
      issue(conn, server, client, grant, scopes)
    else
      {:error, code, description} -> HTTP.error(conn, 400, code, description)
    end
  end

  defp required(params, name) do
    case params[name] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _missing -> {:error, "invalid_request", "#{name} is required"}
    end
  end

  defp verifier_format(verifier) do
    if Regex.match?(@code_verifier, verifier),
      do: :ok,
      else: {:error, "invalid_grant", "code_verifier is malformed"}
  end

  # Finds an unexpired code or refresh token without consuming it, so a
  # request that fails a later check (another client, a wrong verifier)
  # leaves it usable by its rightful client.
  defp lookup(server, secret, type) do
    now = AuthorizationServer.now(server)

    case Store.get_grant(server.store, Secret.hash(secret)) do
      {:ok, %Grant{type: ^type, expires_at: expires_at} = grant} when expires_at > now ->
        {:ok, grant}

      _expired_or_unknown ->
        {:error, "invalid_grant", "the #{label(type)} is invalid or expired"}
    end
  end

  # Marks the code or refresh token used, once every check has passed. A
  # second use means it leaked or was replayed: revoke everything issued
  # from the same authorization.
  defp consume(server, secret, type) do
    case Store.use_grant(server.store, Secret.hash(secret)) do
      {:ok, %Grant{}} ->
        :ok

      {:used, %Grant{} = grant} ->
        revoke_family(server, grant.family, AuthorizationServer.now(server))
        {:error, "invalid_grant", "the #{label(type)} was already used"}

      :error ->
        {:error, "invalid_grant", "the #{label(type)} is invalid or expired"}
    end
  end

  defp label(:code), do: "authorization code"
  defp label(:refresh), do: "refresh token"

  @doc false
  @spec revoke_family(AuthorizationServer.t(), String.t(), integer()) :: :ok
  def revoke_family(server, family, now) do
    until = now + max(server.refresh_token_ttl, server.access_token_ttl)
    Store.revoke_family(server.store, family, until)
  end

  defp same_client(%Grant{client_id: id}, %Client{client_id: id}), do: :ok

  defp same_client(_grant, _client),
    do: {:error, "invalid_grant", "the grant was issued to another client"}

  defp same_redirect_uri(%Grant{redirect_uri: uri}, uri), do: :ok

  defp same_redirect_uri(%Grant{redirect_uri_required: false}, nil), do: :ok

  defp same_redirect_uri(_grant, _uri),
    do: {:error, "invalid_grant", "redirect_uri does not match the authorization request"}

  defp pkce(%Grant{code_challenge: challenge}, verifier) do
    if Plug.Crypto.secure_compare(PKCE.challenge(verifier), challenge),
      do: :ok,
      else: {:error, "invalid_grant", "code_verifier does not match the code challenge"}
  end

  defp same_resource(_grant, nil), do: :ok

  defp same_resource(%Grant{resource: resource}, requested) do
    if ResourceServer.audience_match?(requested, [resource]),
      do: :ok,
      else: {:error, "invalid_target", "resource does not match the authorization"}
  end

  defp narrowed_scopes(%Grant{scopes: scopes}, nil), do: {:ok, scopes}

  defp narrowed_scopes(%Grant{scopes: scopes}, scope) do
    requested = scope |> String.split(" ", trim: true) |> Enum.uniq()

    if requested -- scopes == [],
      do: {:ok, requested},
      else: {:error, "invalid_scope", "scope exceeds the original grant"}
  end

  defp issue(conn, server, client, %Grant{} = grant, scopes) do
    now = AuthorizationServer.now(server)
    base = %{grant | issued_at: now, redirect_uri: nil, code_challenge: nil}

    access_grant = %{
      base
      | type: :access,
        scopes: scopes,
        expires_at: now + server.access_token_ttl
    }

    access = Secret.generate()
    refresh = if refresh?(server, client), do: Secret.generate()

    with :ok <- put(server, access, access_grant),
         :ok <-
           put_refresh(server, refresh, %{
             base
             | type: :refresh,
               expires_at: now + server.refresh_token_ttl
           }) do
      body = %{
        "access_token" => access,
        "token_type" => "Bearer",
        "expires_in" => server.access_token_ttl,
        "scope" => Enum.join(scopes, " ")
      }

      body = if refresh, do: Map.put(body, "refresh_token", refresh), else: body
      HTTP.json(conn, 200, body, no_store: true)
    else
      {:error, :revoked} -> HTTP.error(conn, 400, "invalid_grant", "the grant was revoked")
    end
  end

  defp refresh?(server, client),
    do: server.refresh_tokens and "refresh_token" in client.grant_types

  defp put(server, secret, grant), do: Store.put_grant(server.store, Secret.hash(secret), grant)

  defp put_refresh(_server, nil, _grant), do: :ok
  defp put_refresh(server, secret, grant), do: put(server, secret, grant)
end
