defmodule Snodo.OAuth.AuthorizationServer.Registration do
  @moduledoc false
  # Dynamic client registration (RFC 7591). The server assigns the client
  # ID, and a secret when the client asks for a secret-based token endpoint
  # authentication method. Client management (RFC 7592) is not supported,
  # so the response carries no registration access token.

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.HTTP
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store

  @spec call(Conn.t(), AuthorizationServer.t()) :: Conn.t()
  def call(conn, server) do
    with {:ok, metadata, conn} <- HTTP.read_json(conn, server.max_body_bytes),
         {:ok, client} <- Client.from_metadata(metadata, :registration),
         :ok <- policy(server.registration, client) do
      register(conn, server, client)
    else
      {:error, description, %Conn{} = conn} ->
        HTTP.error(conn, 400, "invalid_client_metadata", description)

      {:error, code, description} ->
        HTTP.error(conn, 400, code, description)
    end
  end

  defp policy(true, _client), do: :ok

  defp policy(policy, client) do
    case AuthorizationServer.invoke(policy, [client]) do
      :ok ->
        :ok

      {:error, description} when is_binary(description) ->
        {:error, "invalid_client_metadata", description}

      other ->
        raise ArgumentError,
              "the :registration policy must return :ok or {:error, description}, " <>
                "got: #{inspect(other)}"
    end
  end

  defp register(conn, server, client) do
    secret = if Client.public?(client), do: nil, else: Secret.generate()

    client = %{
      client
      | client_id: Secret.generate(16),
        client_secret_hash: secret && Secret.hash(secret),
        issued_at: AuthorizationServer.now(server),
        expires_at: nil
    }

    case Store.register_client(server.store, client, server.max_registered_clients) do
      :ok ->
        HTTP.json(conn, 201, Client.registration_response(client, secret), no_store: true)

      {:error, :capacity} ->
        HTTP.error(conn, 503, "temporarily_unavailable", "Client registration capacity reached")

      {:error, :unavailable} ->
        HTTP.error(conn, 503, "temporarily_unavailable", "Client registration unavailable")
    end
  end
end
