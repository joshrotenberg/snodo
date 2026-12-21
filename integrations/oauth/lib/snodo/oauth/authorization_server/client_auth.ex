defmodule Snodo.OAuth.AuthorizationServer.ClientAuth do
  @moduledoc false
  # Client authentication at the token and revocation endpoints (RFC 6749
  # section 2.3): HTTP Basic (client_secret_basic), client_secret in the
  # body (client_secret_post), or client_id alone for a public client
  # (none). A request may use one method, and it must be the method the
  # client registered.

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.Clients
  alias Snodo.OAuth.AuthorizationServer.HTTP
  alias Snodo.OAuth.AuthorizationServer.Secret

  @type failure :: {:error, Conn.t()}

  @doc """
  Authenticates the client, or sends the error response and returns
  `{:error, conn}`.
  """
  @spec authenticate(Conn.t(), AuthorizationServer.t(), map()) :: {:ok, Client.t()} | failure()
  def authenticate(conn, server, params) do
    case {basic(conn), params["client_secret"]} do
      {:malformed, _secret} ->
        invalid_client(conn, "malformed Basic credentials", true)

      {{_id, _secret}, post} when is_binary(post) ->
        {:error, HTTP.error(conn, 400, "invalid_request", "use one client authentication method")}

      {{id, secret}, nil} ->
        if params["client_id"] in [nil, id],
          do: check(conn, server, id, "client_secret_basic", secret),
          else:
            {:error,
             HTTP.error(
               conn,
               400,
               "invalid_request",
               "client_id does not match the Basic credentials"
             )}

      {:none, secret} when is_binary(secret) ->
        check(conn, server, params["client_id"], "client_secret_post", secret)

      {:none, nil} ->
        check(conn, server, params["client_id"], "none", nil)
    end
  end

  defp check(conn, server, client_id, method, secret) do
    basic? = method == "client_secret_basic"

    with {:ok, client} <- resolve(server, client_id),
         :ok <- method(client, method),
         :ok <- secret(client, secret) do
      {:ok, client}
    else
      {:error, description} -> invalid_client(conn, description, basic?)
    end
  end

  defp resolve(_server, nil), do: {:error, "client authentication is required"}
  defp resolve(server, client_id), do: Clients.resolve(server, client_id)

  defp method(%Client{token_endpoint_auth_method: method}, method), do: :ok

  defp method(%Client{token_endpoint_auth_method: registered}, _method),
    do: {:error, "the client must authenticate with #{registered}"}

  defp secret(%Client{token_endpoint_auth_method: "none"}, nil), do: :ok

  defp secret(%Client{client_secret_hash: digest}, secret) do
    if Secret.matches?(secret, digest), do: :ok, else: {:error, "client authentication failed"}
  end

  defp invalid_client(conn, description, basic?) do
    conn =
      if basic?,
        do: Conn.put_resp_header(conn, "www-authenticate", ~s(Basic realm="oauth")),
        else: conn

    {:error, HTTP.error(conn, 401, "invalid_client", description)}
  end

  # The Basic credentials, each form-urlencoded before encoding (RFC 6749
  # section 2.3.1), or :none, or :malformed.
  defp basic(conn) do
    case Conn.get_req_header(conn, "authorization") do
      [] ->
        :none

      [header] ->
        parse_basic(header)

      _several ->
        :malformed
    end
  end

  defp parse_basic(header) do
    with [scheme, encoded] <- String.split(header, " ", parts: 2),
         "basic" <- String.downcase(scheme),
         {:ok, decoded} <- Base.decode64(String.trim(encoded)),
         [id, secret] <- String.split(decoded, ":", parts: 2) do
      {URI.decode_www_form(id), URI.decode_www_form(secret)}
    else
      _other -> :malformed
    end
  rescue
    ArgumentError -> :malformed
  end
end
