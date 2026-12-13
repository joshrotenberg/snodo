defmodule Snodo.OAuth.AuthorizationServer.Authorize do
  @moduledoc false
  # The authorization endpoint. A request whose client or redirect URI
  # cannot be trusted gets a 400 page; any other invalid request is
  # redirected with an error (RFC 6749 section 4.1.2.1). A valid request is
  # stored, bound to the browser, and handed to the consent callback.

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.AuthorizationRequest
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.Clients
  alias Snodo.OAuth.AuthorizationServer.HTTP
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store
  alias Snodo.OAuth.ResourceServer

  @code_challenge ~r/\A[A-Za-z0-9\-._~]{43,128}\z/
  @nonce ~r/\A[A-Za-z0-9_\-]{43}\z/

  @spec call(Conn.t(), AuthorizationServer.t()) :: Conn.t()
  def call(conn, server) do
    with {:ok, pairs} <- HTTP.decode_query(conn.query_string),
         {params, duplicates} = HTTP.params(pairs, ["resource"]),
         :ok <- trusted_params_unique(duplicates),
         {:ok, client} <- Clients.resolve(server, params["client_id"]),
         {:ok, redirect_uri} <- redirect_uri(client, params["redirect_uri"]) do
      state = params["state"]

      case validate(server, client, params, duplicates) do
        {:ok, scopes, resource, code_challenge} ->
          start(conn, server, client, params, redirect_uri, scopes, resource, code_challenge)

        {:error, code, description} ->
          AuthorizationServer.redirect(conn, server, redirect_uri, state, [
            {"error", code},
            {"error_description", description}
          ])
      end
    else
      {:error, description} -> HTTP.bad_request_page(conn, description)
    end
  end

  defp trusted_params_unique(duplicates) do
    case Enum.find(duplicates, &(&1 in ["client_id", "redirect_uri"])) do
      nil -> :ok
      name -> {:error, "#{name} appears more than once"}
    end
  end

  defp redirect_uri(%Client{redirect_uris: [only]}, nil), do: {:ok, only}

  defp redirect_uri(%Client{}, nil),
    do: {:error, "redirect_uri is required when the client registered more than one"}

  defp redirect_uri(%Client{} = client, redirect_uri) do
    if Client.redirect_uri_allowed?(client, redirect_uri),
      do: {:ok, redirect_uri},
      else: {:error, "redirect_uri is not registered for this client"}
  end

  defp validate(server, client, params, duplicates) do
    with :ok <- no_duplicates(duplicates),
         :ok <- response_type(params["response_type"]),
         :ok <- grant_allowed(client),
         {:ok, code_challenge} <- code_challenge(params),
         {:ok, scopes} <- scopes(server, client, params["scope"]),
         {:ok, resource} <- resource(server, Map.get(params, "resource", [])) do
      {:ok, scopes, resource, code_challenge}
    end
  end

  defp no_duplicates([]), do: :ok

  defp no_duplicates([name | _rest]),
    do: {:error, "invalid_request", "#{name} appears more than once"}

  defp response_type("code"), do: :ok
  defp response_type(nil), do: {:error, "invalid_request", "response_type is required"}

  defp response_type(_other),
    do: {:error, "unsupported_response_type", "only response_type=code is supported"}

  defp grant_allowed(%Client{grant_types: grant_types}) do
    if "authorization_code" in grant_types,
      do: :ok,
      else: {:error, "unauthorized_client", "the client may not use the authorization code grant"}
  end

  defp code_challenge(%{"code_challenge_method" => "S256", "code_challenge" => challenge})
       when is_binary(challenge) do
    if Regex.match?(@code_challenge, challenge),
      do: {:ok, challenge},
      else: {:error, "invalid_request", "code_challenge is malformed"}
  end

  defp code_challenge(%{"code_challenge" => _challenge, "code_challenge_method" => _method}),
    do: {:error, "invalid_request", "code_challenge_method must be S256"}

  defp code_challenge(%{"code_challenge" => _challenge}),
    do: {:error, "invalid_request", "code_challenge_method must be S256"}

  defp code_challenge(_params),
    do: {:error, "invalid_request", "PKCE is required: send code_challenge with method S256"}

  defp scopes(server, client, nil) do
    allowed = client.scope || server.default_scopes
    {:ok, Enum.filter(server.default_scopes, &(&1 in allowed))}
  end

  defp scopes(server, client, scope) do
    requested = scope |> String.split(" ", trim: true) |> Enum.uniq()
    allowed = client.scope || server.scopes_supported

    case Enum.reject(requested, &(&1 in server.scopes_supported and &1 in allowed)) do
      [] -> {:ok, requested}
      unknown -> {:error, "invalid_scope", "scope not allowed: #{Enum.join(unknown, " ")}"}
    end
  end

  defp resource(%AuthorizationServer{resources: [only]}, []), do: {:ok, only}

  defp resource(%AuthorizationServer{}, []),
    do: {:error, "invalid_target", "resource is required"}

  defp resource(server, [resource]) do
    canonical = ResourceServer.resource!(resource)

    if canonical in server.resources,
      do: {:ok, canonical},
      else: {:error, "invalid_target", "unknown resource"}
  rescue
    ArgumentError -> {:error, "invalid_target", "resource must be an absolute URI"}
  end

  defp resource(_server, _resources),
    do: {:error, "invalid_target", "only one resource may be requested"}

  defp start(conn, server, client, params, redirect_uri, scopes, resource, code_challenge) do
    conn = Conn.fetch_cookies(conn)
    nonce = browser_nonce(conn, server)
    id = Secret.generate()
    now = AuthorizationServer.now(server)

    request = %AuthorizationRequest{
      client_id: client.client_id,
      client_name: client.client_name,
      redirect_uri: redirect_uri,
      scopes: scopes,
      resource: resource,
      state: params["state"],
      params: Map.reject(params, fn {_key, value} -> is_list(value) end),
      code_challenge: code_challenge,
      browser_hash: Secret.hash(nonce),
      created_at: now,
      expires_at: now + server.request_ttl
    }

    :ok = Store.put_request(server.store, Secret.hash(id), request)

    conn =
      conn
      |> Conn.put_resp_cookie(server.cookie.name, nonce,
        http_only: true,
        secure: server.cookie.secure,
        same_site: "Lax",
        max_age: server.request_ttl,
        path: "/"
      )
      |> Conn.put_resp_header("cache-control", "no-store")

    conn
    |> then(&AuthorizationServer.invoke(server.consent, [&1, %{request | id: id}]))
    |> Conn.halt()
  end

  # One nonce per browser: a second authorization started in the same
  # browser keeps the cookie, so both pending requests stay valid.
  defp browser_nonce(conn, server) do
    case conn.req_cookies[server.cookie.name] do
      nonce when is_binary(nonce) ->
        if Regex.match?(@nonce, nonce), do: nonce, else: Secret.generate()

      nil ->
        Secret.generate()
    end
  end
end
