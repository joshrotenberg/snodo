defmodule Snodo.OAuth.AuthorizationServer.Revocation do
  @moduledoc false
  # Token revocation (RFC 7009). Revoking a refresh token revokes its
  # family, including the access tokens issued from the same authorization;
  # revoking an access token revokes that token. The response is 200 for an
  # unknown token, an expired one, and one issued to another client, so it
  # reveals nothing about which tokens exist. An expired grant is ignored
  # even when the store has retained it.

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.ClientAuth
  alias Snodo.OAuth.AuthorizationServer.Grant
  alias Snodo.OAuth.AuthorizationServer.HTTP
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store
  alias Snodo.OAuth.AuthorizationServer.Token

  @spec call(Conn.t(), AuthorizationServer.t()) :: Conn.t()
  def call(conn, server) do
    with {:ok, pairs, conn} <- HTTP.read_form(conn, server.max_body_bytes),
         {params, []} <- HTTP.params(pairs),
         {:ok, client} <- ClientAuth.authenticate(conn, server, params),
         {:ok, token} <- token(params),
         :ok <- revoke(server, client.client_id, Secret.hash(token)) do
      conn
      |> Conn.put_resp_header("cache-control", "no-store")
      |> Conn.send_resp(200, "")
      |> Conn.halt()
    else
      {:error, description, conn} ->
        HTTP.error(conn, 400, "invalid_request", description)

      {_params, [name | _rest]} ->
        HTTP.error(conn, 400, "invalid_request", "#{name} appears more than once")

      {:error, %Conn{} = conn} ->
        conn

      {:error, :unavailable} ->
        HTTP.error(
          conn,
          503,
          "temporarily_unavailable",
          "the token could not be checked for revocation"
        )

      :missing_token ->
        HTTP.error(conn, 400, "invalid_request", "token is required")
    end
  end

  defp token(%{"token" => token}) when is_binary(token) and token != "", do: {:ok, token}
  defp token(_params), do: :missing_token

  defp revoke(server, client_id, key) do
    grant = Store.get_grant(server.store, key)
    now = AuthorizationServer.now(server)

    case grant do
      {:ok, %Grant{type: :refresh, client_id: ^client_id, family: family, expires_at: expires_at}}
      when expires_at > now ->
        Token.revoke_family(server, family, now)

      {:ok, %Grant{type: :access, client_id: ^client_id, expires_at: expires_at}}
      when expires_at > now ->
        Store.delete_grant(server.store, key)

      {:error, :unavailable} = error ->
        error

      _other ->
        :ok
    end
  end
end
