defmodule Snodo.OAuth.AuthorizationServer.Clients do
  @moduledoc false
  # Resolves a client ID: a configured client, a client ID metadata document
  # (fetched and cached in the store), or a registered client.

  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.ClientMetadataDocument
  alias Snodo.OAuth.AuthorizationServer.Store

  @spec resolve(AuthorizationServer.t(), term()) :: {:ok, Client.t()} | {:error, String.t()}
  def resolve(%AuthorizationServer{} = server, client_id)
      when is_binary(client_id) and client_id != "" do
    cond do
      Map.has_key?(server.clients, client_id) ->
        {:ok, Map.fetch!(server.clients, client_id)}

      Client.url?(client_id) ->
        metadata_document(server, client_id)

      true ->
        registered(server, client_id)
    end
  end

  def resolve(%AuthorizationServer{}, _client_id), do: {:error, "client_id is required"}

  defp registered(server, client_id) do
    case Store.get_client(server.store, client_id) do
      {:ok, %Client{source: :registration} = client} -> {:ok, client}
      _other -> {:error, "unknown client"}
    end
  end

  defp metadata_document(%AuthorizationServer{client_metadata_documents: nil}, _url),
    do: {:error, "this server does not accept client ID metadata documents"}

  defp metadata_document(server, url) do
    now = AuthorizationServer.now(server)

    case Store.get_client(server.store, url) do
      {:ok, %Client{source: :metadata_document, expires_at: expires_at} = client}
      when expires_at > now ->
        {:ok, client}

      _stale_or_missing ->
        fetch(server, url, now)
    end
  end

  defp fetch(server, url, now) do
    case ClientMetadataDocument.fetch(url, server.client_metadata_documents) do
      {:ok, client, ttl} ->
        client = %{client | issued_at: now, expires_at: now + ttl}
        if ttl > 0, do: Store.put_client(server.store, client)
        {:ok, client}

      {:error, description} ->
        {:error, "client ID metadata document: " <> description}
    end
  end
end
