defmodule Snodo.OAuth.AuthorizationServerTest do
  use ExUnit.Case, async: true

  import Plug.Test
  import SnodoTest.AuthorizationServerHelpers

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.AuthorizationRequest
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store
  alias Snodo.OAuth.AuthorizationServer.Store.Memory
  alias Snodo.OAuth.AuthorizationServer.Verifier
  alias Snodo.OAuth.Client.PKCE
  alias Snodo.OAuth.ResourceServer.Bearer
  alias Snodo.OAuth.ResourceServer.Native
  alias Snodo.Transport.StreamableHTTP.Request
  alias Snodo.Transport.StreamableHTTP.Response

  @callback_uri "https://client.example.test/callback"

  defmodule TransientStore do
    @moduledoc false
    @behaviour Store

    defdelegate put_client(store, client), to: Memory
    defdelegate get_client(store, client_id), to: Memory
    defdelegate put_request(store, key, request), to: Memory
    defdelegate take_request(store, key), to: Memory

    def get_request(store, key),
      do: result(:get_request, fn -> Memory.get_request(store, key) end)

    def approve_request(store, key, request, replacement, now),
      do:
        result(:approve_request, fn ->
          Memory.approve_request(store, key, request, replacement, now)
        end)

    defdelegate put_grant(store, key, grant), to: Memory
    defdelegate delete_grant(store, key), to: Memory
    defdelegate revoke_family(store, family, until), to: Memory

    def fail_next(operation) do
      Process.put({__MODULE__, operation}, true)
      :ok
    end

    def register_client(store, client, limit),
      do: result(:register_client, fn -> Memory.register_client(store, client, limit) end)

    def get_grant(store, key), do: result(:get_grant, fn -> Memory.get_grant(store, key) end)

    def exchange_grant(store, key, grant, replacements, now),
      do:
        result(:exchange_grant, fn ->
          Memory.exchange_grant(store, key, grant, replacements, now)
        end)

    defp result(operation, call) do
      if Process.delete({__MODULE__, operation}), do: {:error, :unavailable}, else: call.()
    end
  end

  describe "new/1" do
    test "derives the endpoint paths from the issuer's path" do
      root = start_server()

      assert root.paths == %{
               metadata: "/.well-known/oauth-authorization-server",
               authorize: "/authorize",
               token: "/token",
               register: "/register",
               revoke: "/revoke"
             }

      nested = start_server(issuer: "https://Example.test/oauth/")
      assert nested.issuer == "https://example.test/oauth"
      assert nested.paths.metadata == "/.well-known/oauth-authorization-server/oauth"
      assert nested.paths.token == "/oauth/token"
    end

    test "requires the store's registration callback when registration is enabled" do
      assert_raise ArgumentError, ~r/must implement register_client\/3/, fn ->
        start_server(store: {__MODULE__, :unused})
      end
    end

    test "refuses invalid options" do
      store = {Memory, :unused}
      base = [issuer: issuer(), resources: [resource()], store: store, consent: &consent/2]

      for {key, value} <- [
            issuer: "http://auth.example.test",
            issuer: "https://auth.example.test?x=1",
            resources: [],
            consent: fn _conn -> :ok end,
            scopes_supported: ["has space"],
            default_scopes: ["mcp:admin"],
            access_token_ttl: 0,
            max_registered_clients: 0,
            cookie: [max_pending: 0],
            paths: [token: "token"],
            paths: [token: "/authorize"],
            clients: [%{"client_id" => "c", "redirect_uris" => ["ftp://x"]}],
            clients: [
              %{
                "client_id" => "c",
                "redirect_uris" => [@callback_uri],
                "client_secret" => "short"
              }
            ],
            client_metadata_documents: [timeout_ms: -1],
            unknown: true
          ] do
        assert_raise ArgumentError, fn ->
          AuthorizationServer.new(Keyword.put(base, key, value))
        end
      end
    end
  end

  describe "metadata" do
    test "is served at the well-known path with the advertised capabilities" do
      server =
        start_server(
          client_metadata_documents: true,
          metadata: %{"service_documentation" => "https://docs.example.test"}
        )

      response = call(server, conn(:get, "/.well-known/oauth-authorization-server"))
      assert response.status == 200
      assert response.halted

      assert JSON.decode!(response.resp_body) == %{
               "issuer" => "https://auth.example.test",
               "authorization_endpoint" => "https://auth.example.test/authorize",
               "token_endpoint" => "https://auth.example.test/token",
               "registration_endpoint" => "https://auth.example.test/register",
               "revocation_endpoint" => "https://auth.example.test/revoke",
               "scopes_supported" => ["mcp:read", "mcp:write"],
               "response_types_supported" => ["code"],
               "response_modes_supported" => ["query"],
               "grant_types_supported" => ["authorization_code", "refresh_token"],
               "token_endpoint_auth_methods_supported" => [
                 "none",
                 "client_secret_basic",
                 "client_secret_post"
               ],
               "revocation_endpoint_auth_methods_supported" => [
                 "none",
                 "client_secret_basic",
                 "client_secret_post"
               ],
               "code_challenge_methods_supported" => ["S256"],
               "authorization_response_iss_parameter_supported" => true,
               "client_id_metadata_document_supported" => true,
               "service_documentation" => "https://docs.example.test"
             }

      assert AuthorizationServer.metadata(server)["issuer"] == "https://auth.example.test"
    end

    test "leaves out registration when it is off, and answers 405 to other methods" do
      server =
        start_server(
          registration: false,
          refresh_tokens: false,
          scopes_supported: [],
          metadata: %{
            "registration_endpoint" => issuer() <> "/custom",
            "client_id_metadata_document_supported" => true,
            "scopes_supported" => ["obsolete"],
            "service_documentation" => "https://docs.example.test"
          }
        )

      document = AuthorizationServer.metadata(server)
      refute Map.has_key?(document, "registration_endpoint")
      refute Map.has_key?(document, "client_id_metadata_document_supported")
      refute Map.has_key?(document, "scopes_supported")
      assert document["service_documentation"] == "https://docs.example.test"
      assert document["grant_types_supported"] == ["authorization_code"]

      assert call(server, conn(:post, "/.well-known/oauth-authorization-server")).status == 405
      assert call(server, conn(:post, "/register", "{}")).status == 404
    end

    test "other paths pass through" do
      server = start_server()
      conn = call(server, conn(:get, "/mcp"))
      refute conn.halted
      assert conn.state == :unset
    end
  end

  describe "registration" do
    test "a public client gets an ID and no secret" do
      server = start_server()

      assert {201, body} =
               register(server, %{
                 "client_name" => "Claude",
                 "redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"],
                 "token_endpoint_auth_method" => "none",
                 "grant_types" => ["refresh_token", "authorization_code"],
                 "response_types" => ["code"],
                 "client_uri" => "https://claude.ai",
                 "client_id" => "chosen-by-client",
                 "ignored_field" => "x"
               })

      assert %{
               "client_id" => client_id,
               "client_id_issued_at" => issued_at,
               "client_name" => "Claude",
               "redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"],
               "token_endpoint_auth_method" => "none",
               "grant_types" => ["authorization_code", "refresh_token"],
               "response_types" => ["code"],
               "client_uri" => "https://claude.ai"
             } = body

      assert client_id != "chosen-by-client"
      assert is_integer(issued_at)
      refute Map.has_key?(body, "client_secret")
      refute Map.has_key?(body, "ignored_field")
    end

    test "a client without an auth method is confidential and gets a secret (RFC 7591 default)" do
      server = start_server()
      assert {201, body} = register(server, %{"redirect_uris" => [@callback_uri]})
      assert body["token_endpoint_auth_method"] == "client_secret_basic"
      assert body["client_secret_expires_at"] == 0
      assert byte_size(body["client_secret"]) == 43
      assert body["grant_types"] == ["authorization_code"]
    end

    test "refuses new registrations at capacity and retains issued client IDs" do
      server = start_server(max_registered_clients: 1)
      metadata = %{"redirect_uris" => [@callback_uri]}

      assert {201, %{"client_id" => id}} = register(server, metadata)

      assert {503,
              %{
                "error" => "temporarily_unavailable",
                "error_description" => "Client registration capacity reached"
              }} = register(server, metadata)

      assert {:ok, %{client_id: ^id}} = Store.get_client(server.store, id)
    end

    test "a failed registration write leaves the slot available" do
      server = start_server(max_registered_clients: 1)
      {Memory, memory} = server.store
      server = %{server | store: {TransientStore, memory}}
      metadata = %{"redirect_uris" => [@callback_uri]}

      TransientStore.fail_next(:register_client)

      assert {503, %{"error" => "temporarily_unavailable"}} = register(server, metadata)
      assert {201, %{"client_id" => id}} = register(server, metadata)
      assert {:ok, %{client_id: ^id}} = Store.get_client(server.store, id)
    end

    test "refuses invalid metadata" do
      server = start_server()

      for {metadata, error} <- [
            {%{}, "invalid_redirect_uri"},
            {%{"redirect_uris" => []}, "invalid_redirect_uri"},
            {%{"redirect_uris" => ["http://evil.example.test/cb"]}, "invalid_redirect_uri"},
            {%{"redirect_uris" => ["https://client.example.test/cb#frag"]},
             "invalid_redirect_uri"},
            {%{"redirect_uris" => ["relative/path"]}, "invalid_redirect_uri"},
            {%{
               "redirect_uris" => [@callback_uri],
               "token_endpoint_auth_method" => "private_key_jwt"
             }, "invalid_client_metadata"},
            {%{"redirect_uris" => [@callback_uri], "grant_types" => ["client_credentials"]},
             "invalid_client_metadata"},
            {%{"redirect_uris" => [@callback_uri], "grant_types" => ["refresh_token"]},
             "invalid_client_metadata"},
            {%{"redirect_uris" => [@callback_uri], "response_types" => ["token"]},
             "invalid_client_metadata"},
            {%{"redirect_uris" => [@callback_uri], "client_name" => 7},
             "invalid_client_metadata"},
            {%{"redirect_uris" => [@callback_uri], "scope" => ""}, "invalid_client_metadata"}
          ] do
        assert {400, %{"error" => ^error}} = register(server, metadata), inspect(metadata)
      end
    end

    test "accepts loopback and private-use redirect URIs" do
      server = start_server()

      for uri <- [
            "http://127.0.0.1:33418/callback",
            "http://localhost/callback",
            "http://[::1]:8080/cb",
            "com.example.app:/oauth2redirect"
          ] do
        assert {201, _body} =
                 register(server, %{
                   "redirect_uris" => [uri],
                   "token_endpoint_auth_method" => "none"
                 })
      end
    end

    test "refuses a body that is not a JSON object" do
      server = start_server()

      for {body, type} <- [
            {"[]", "application/json"},
            {"{", "application/json"},
            {"{}", "text/plain"}
          ] do
        conn = conn(:post, "/register", body) |> Conn.put_req_header("content-type", type)
        response = call(server, conn)
        assert response.status == 400
        assert JSON.decode!(response.resp_body)["error"] == "invalid_client_metadata"
      end
    end

    test "applies the registration policy" do
      policy = fn client ->
        if Enum.all?(client.redirect_uris, &String.starts_with?(&1, "https://claude.ai/")),
          do: :ok,
          else: {:error, "redirect URI host not allowed"}
      end

      server = start_server(registration: policy)

      assert {201, _body} =
               register(server, %{
                 "redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"],
                 "token_endpoint_auth_method" => "none"
               })

      assert {400,
              %{
                "error" => "invalid_client_metadata",
                "error_description" => "redirect URI host not allowed"
              }} =
               register(server, %{"redirect_uris" => [@callback_uri]})
    end

    test "refuses a body over :max_body_bytes" do
      server = start_server(max_body_bytes: 64)
      big = %{"redirect_uris" => [@callback_uri], "client_name" => String.duplicate("a", 100)}
      assert {400, %{"error" => "invalid_client_metadata"}} = register(server, big)
    end
  end

  describe "authorization requests" do
    setup do
      server = start_server()
      %{server: server, client_id: public_client(server)}
    end

    test "a valid request reaches the consent callback with a browser cookie", %{
      server: server,
      client_id: client_id
    } do
      {params, verifier} = authorization_params(client_id, %{"login_hint" => "ada"})
      response = authorize(server, params)

      assert response.status == 200
      assert response.halted
      assert Conn.get_resp_header(response, "cache-control") == ["no-store"]

      assert_received {:consent, %AuthorizationRequest{} = request}
      assert String.starts_with?(request.browser_cookie, "_snodo_oauth_")

      assert %{value: nonce, http_only: true, same_site: "Lax", secure: true, path: "/"} =
               response.resp_cookies[request.browser_cookie]

      assert byte_size(nonce) == 43
      assert request.id == response.resp_body
      assert request.client_id == client_id
      assert request.client_name == "Test Client"
      assert request.redirect_uri == @callback_uri
      assert request.scopes == ["mcp:read"]
      assert request.resource == resource()
      assert request.state == "xyz"
      assert request.params["login_hint"] == "ada"
      assert request.code_challenge == PKCE.challenge(verifier)
    end

    test "untrusted client or redirect URI gets a 400 page, not a redirect", %{
      server: server,
      client_id: client_id
    } do
      {params, _verifier} = authorization_params(client_id)

      for bad <- [
            Map.delete(params, "client_id"),
            Map.put(params, "client_id", "nope"),
            Map.put(params, "redirect_uri", "https://evil.example.test/callback"),
            Map.put(params, "redirect_uri", @callback_uri <> "/extra")
          ] do
        response = authorize(server, bad)
        assert response.status == 400
        assert Conn.get_resp_header(response, "location") == []
        assert response.resp_body =~ "Invalid authorization request"
      end

      duplicated = Enum.to_list(params) ++ [{"redirect_uri", "https://evil.example.test/cb"}]
      assert authorize(server, duplicated).status == 400

      assert call(server, conn(:get, "/authorize?client_id=%zz")).status == 400
      refute_received {:consent, _request}
    end

    test "other errors redirect with state and iss", %{server: server, client_id: client_id} do
      {params, _verifier} = authorization_params(client_id)

      for {bad, error} <- [
            {Map.delete(params, "response_type"), "invalid_request"},
            {Map.put(params, "response_type", "token"), "unsupported_response_type"},
            {Map.delete(params, "code_challenge"), "invalid_request"},
            {Map.put(params, "code_challenge_method", "plain"), "invalid_request"},
            {Map.delete(params, "code_challenge_method"), "invalid_request"},
            {Map.put(params, "code_challenge", "short"), "invalid_request"},
            {Map.put(params, "scope", "mcp:admin"), "invalid_scope"},
            {Map.put(params, "resource", "https://other.example.test/mcp"), "invalid_target"},
            {Map.put(params, "resource", "not a uri"), "invalid_target"}
          ] do
        response = authorize(server, bad)
        query = redirect_query(response)
        assert query["error"] == error, inspect({bad, query})
        assert query["state"] == "xyz"
        assert query["iss"] == "https://auth.example.test"
        assert String.starts_with?(location(response), @callback_uri <> "?")
      end

      two_resources = Enum.to_list(params) ++ [{"resource", resource()}, {"resource", resource()}]
      assert redirect_query(authorize(server, two_resources))["error"] == "invalid_target"

      repeated = Enum.to_list(params) ++ [{"scope", "mcp:write"}]
      assert redirect_query(authorize(server, repeated))["error"] == "invalid_request"
      refute_received {:consent, _request}
    end

    test "defaults: scopes, resource, and a single registered redirect URI", %{
      server: server,
      client_id: client_id
    } do
      {params, _verifier} = authorization_params(client_id)

      params =
        params
        |> Map.delete("scope")
        |> Map.delete("redirect_uri")
        |> Map.put("resource", "HTTPS://MCP.example.test/mcp")

      assert authorize(server, params).status == 200
      assert_received {:consent, request}
      assert request.scopes == ["mcp:read", "mcp:write"]
      assert request.resource == resource()
      assert request.redirect_uri == @callback_uri
    end

    test "a loopback redirect URI matches on any port" do
      server = start_server()

      client_id =
        public_client(server, %{
          "redirect_uris" => ["http://127.0.0.1/callback", "http://localhost:1234/cb"]
        })

      for uri <- [
            "http://127.0.0.1:53111/callback",
            "http://127.0.0.1/callback",
            "http://localhost:9/cb"
          ] do
        {params, _verifier} = authorization_params(client_id, %{"redirect_uri" => uri})
        assert authorize(server, params).status == 200, uri
      end

      for uri <- [
            "http://127.0.0.1:53111/other",
            "http://localhost:9/callback",
            "https://127.0.0.1:53111/callback"
          ] do
        {params, _verifier} = authorization_params(client_id, %{"redirect_uri" => uri})
        assert authorize(server, params).status == 400, uri
      end
    end

    test "a client's registered scope limits what it may request" do
      server = start_server()
      client_id = public_client(server, %{"scope" => "mcp:read"})

      {params, _verifier} = authorization_params(client_id, %{"scope" => "mcp:write"})
      assert redirect_query(authorize(server, params))["error"] == "invalid_scope"

      {params, _verifier} = authorization_params(client_id)
      assert authorize(server, Map.delete(params, "scope")).status == 200
      assert_received {:consent, %{scopes: ["mcp:read"]}}
    end

    test "with several resources, the request must name one" do
      server = start_server(resources: [resource(), "https://mcp.example.test/other"])
      client_id = public_client(server)
      {params, _verifier} = authorization_params(client_id)
      assert redirect_query(authorize(server, params))["error"] == "invalid_target"

      assert authorize(server, Map.put(params, "resource", "https://mcp.example.test/other")).status ==
               200
    end

    test "only GET is served", %{server: server} do
      assert call(server, conn(:post, "/authorize")).status == 405
    end
  end

  describe "approve and deny" do
    setup do
      server = start_server()
      %{server: server, client_id: public_client(server)}
    end

    test "approve redirects with a code, the state, and iss, preserving the redirect URI's query",
         %{server: server} do
      client_id = public_client(server, %{"redirect_uris" => [@callback_uri <> "?tenant=a"]})

      {params, _verifier} =
        authorization_params(client_id, %{"redirect_uri" => @callback_uri <> "?tenant=a"})

      started = authorize(server, params)

      assert {:ok, approved} =
               AuthorizationServer.approve(browser(started), server, started.resp_body,
                 subject: "ada"
               )

      assert approved.halted
      assert Conn.get_resp_header(approved, "cache-control") == ["no-store"]
      query = redirect_query(approved)

      assert %{
               "tenant" => "a",
               "state" => "xyz",
               "iss" => "https://auth.example.test",
               "code" => code
             } = query

      assert byte_size(code) == 43
    end

    test "approval can retry after a failed store read or commit", %{
      server: server,
      client_id: id
    } do
      {Memory, memory} = server.store
      server = %{server | store: {TransientStore, memory}}
      {params, verifier} = authorization_params(id)
      started = authorize(server, params)
      consent = browser(started)

      for operation <- [:get_request, :approve_request] do
        TransientStore.fail_next(operation)

        assert {:error, :unavailable} =
                 AuthorizationServer.approve(consent, server, started.resp_body, subject: "ada")
      end

      assert {:ok, approved} =
               AuthorizationServer.approve(consent, server, started.resp_body, subject: "ada")

      assert %{"code" => code} = redirect_query(approved)

      assert {200, %{"access_token" => _token}, _conn} =
               token(server, %{
                 "grant_type" => "authorization_code",
                 "code" => code,
                 "code_verifier" => verifier,
                 "client_id" => id,
                 "redirect_uri" => @callback_uri
               })

      assert {:error, :unknown_request} =
               AuthorizationServer.deny(consent, server, started.resp_body)
    end

    test "a request is decided once", %{server: server, client_id: client_id} do
      {params, _verifier} = authorization_params(client_id)
      started = authorize(server, params)

      assert {:ok, _conn} =
               AuthorizationServer.approve(browser(started), server, started.resp_body,
                 subject: "ada"
               )

      assert {:error, :unknown_request} =
               AuthorizationServer.approve(browser(started), server, started.resp_body,
                 subject: "ada"
               )

      assert {:error, :unknown_request} =
               AuthorizationServer.deny(browser(started), server, started.resp_body)

      assert {:error, :unknown_request} =
               AuthorizationServer.approve(browser(started), server, "made-up", subject: "ada")
    end

    test "another browser cannot decide the request", %{server: server, client_id: client_id} do
      {params, _verifier} = authorization_params(client_id)
      started = authorize(server, params)

      assert {:error, :browser_mismatch} =
               AuthorizationServer.approve(conn(:post, "/consent"), server, started.resp_body,
                 subject: "ada"
               )

      assert {:ok, approved} =
               AuthorizationServer.approve(browser(started), server, started.resp_body,
                 subject: "ada"
               )

      assert %{"code" => _code} = redirect_query(approved)

      started = authorize(server, params)
      [cookie_name] = Map.keys(started.resp_cookies)
      other = put_req_cookie(conn(:post, "/consent"), cookie_name, String.duplicate("a", 43))

      assert {:error, :browser_mismatch} =
               AuthorizationServer.deny(other, server, started.resp_body)
    end

    test "two authorizations started before the browser has either cookie can both be decided", %{
      server: server,
      client_id: client_id
    } do
      {first_params, _verifier} = authorization_params(client_id, %{"state" => "first"})
      {second_params, _verifier} = authorization_params(client_id, %{"state" => "second"})
      first = authorize(server, first_params)
      second = authorize(server, second_params)
      [first_cookie] = Map.keys(first.resp_cookies)
      [second_cookie] = Map.keys(second.resp_cookies)
      assert first_cookie != second_cookie

      consent = first |> browser() |> recycle_cookies(second)

      assert {:ok, approved} =
               AuthorizationServer.approve(consent, server, first.resp_body, subject: "ada")

      assert %{"code" => _code, "state" => "first"} = redirect_query(approved)
      assert [{^first_cookie, %{max_age: 0}}] = Map.to_list(approved.resp_cookies)

      assert {:ok, denied} = AuthorizationServer.deny(browser(approved), server, second.resp_body)
      assert %{"error" => "access_denied", "state" => "second"} = redirect_query(denied)
      assert [{^second_cookie, %{max_age: 0}}] = Map.to_list(denied.resp_cookies)
    end

    test "a pending request with a legacy shared cookie can still be decided", %{
      server: server,
      client_id: client_id
    } do
      {params, _verifier} = authorization_params(client_id)
      started = authorize(server, params)
      key = Secret.hash(started.resp_body)
      assert {:ok, pending} = Store.take_request(server.store, key)
      :ok = Store.put_request(server.store, key, Map.delete(pending, :browser_cookie))
      nonce = started.resp_cookies[pending.browser_cookie].value
      consent = put_req_cookie(conn(:post, "/consent"), server.cookie.name, nonce)

      assert {:ok, approved} =
               AuthorizationServer.approve(consent, server, started.resp_body, subject: "ada")

      assert %{"code" => _code} = redirect_query(approved)
      assert approved.resp_cookies == %{}
    end

    test "completing a pending authorization frees space for another" do
      server = start_server(cookie: [name: "oauth_consent", max_pending: 2])
      client_id = public_client(server)
      {params, _verifier} = authorization_params(client_id)
      unrelated = "oauth_consent_" <> String.duplicate("A", 42) <> "B"

      session =
        conn(:get, "/")
        |> put_req_cookie("oauth_consent_session", "signed-in")
        |> put_req_cookie(unrelated, "preference")

      first = authorize(server, params, session)
      assert_received {:consent, first_request}
      assert String.starts_with?(first_request.browser_cookie, "oauth_consent_")
      second = authorize(server, params, first)
      assert_received {:consent, _request}

      limited = authorize(server, params, second)
      assert %{"error" => "temporarily_unavailable", "state" => "xyz"} = redirect_query(limited)
      assert limited.resp_cookies == %{}
      refute_received {:consent, _request}

      assert {:ok, approved} =
               AuthorizationServer.approve(browser(second), server, first.resp_body,
                 subject: "ada"
               )

      assert authorize(server, params, approved).status == 200
      assert_received {:consent, _request}
    end

    test "a request expires", %{client_id: _client_id} do
      {clock, clock_fun} = fake_clock()
      server = start_server(clock: clock_fun, request_ttl: 30)
      client_id = public_client(server)
      {params, _verifier} = authorization_params(client_id)
      started = authorize(server, params)
      advance(clock, 30)

      assert {:error, :expired} =
               AuthorizationServer.approve(browser(started), server, started.resp_body,
                 subject: "ada"
               )
    end

    test "the consent callback may approve within the authorization request" do
      {:ok, agent} = Agent.start_link(fn -> nil end)

      auto_approve = fn conn, request ->
        server = Agent.get(agent, & &1)
        {:ok, conn} = AuthorizationServer.approve(conn, server, request, subject: "known-user")
        conn
      end

      server = start_server(consent: auto_approve)
      Agent.update(agent, fn _ -> server end)
      client_id = public_client(server)
      {params, _verifier} = authorization_params(client_id)
      approved = authorize(server, params)
      assert %{"code" => _code} = redirect_query(approved)
      assert [{_cookie, %{max_age: 0}}] = Map.to_list(approved.resp_cookies)
    end

    test "deny redirects with access_denied", %{server: server, client_id: client_id} do
      {params, _verifier} = authorization_params(client_id)
      started = authorize(server, params)

      assert {:ok, denied} =
               AuthorizationServer.deny(browser(started), server, started.resp_body,
                 description: "no thanks"
               )

      assert redirect_query(denied) == %{
               "error" => "access_denied",
               "error_description" => "no thanks",
               "state" => "xyz",
               "iss" => "https://auth.example.test"
             }
    end

    test "approve validates its options", %{server: server, client_id: client_id} do
      {params, _verifier} = authorization_params(client_id)
      started = authorize(server, params)

      assert_raise ArgumentError, fn ->
        AuthorizationServer.approve(browser(started), server, started.resp_body, subject: "")
      end

      assert_raise ArgumentError, fn ->
        AuthorizationServer.approve(browser(started), server, started.resp_body,
          subject: "a",
          claims: %{role: :x}
        )
      end

      assert_raise ArgumentError, fn ->
        AuthorizationServer.approve(browser(started), server, started.resp_body,
          subject: "a",
          scopes: ["mcp:write"]
        )
      end

      assert {:ok, approved} =
               AuthorizationServer.approve(browser(started), server, started.resp_body,
                 subject: "ada",
                 scopes: ["mcp:read"]
               )

      assert %{"code" => _code} = redirect_query(approved)
    end
  end

  describe "the authorization_code grant" do
    setup do
      server = start_server()
      %{server: server, client_id: public_client(server)}
    end

    test "issues an access token and a refresh token", %{server: server, client_id: client_id} do
      {code, verifier, _query} =
        code(server, client_id, %{}, subject: "ada", claims: %{"role" => "admin"})

      params = %{
        "grant_type" => "authorization_code",
        "code" => code,
        "code_verifier" => verifier,
        "client_id" => client_id,
        "redirect_uri" => @callback_uri,
        "resource" => resource()
      }

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, Map.delete(params, "redirect_uri"))

      assert {200, body, response} = token(server, params)

      assert %{
               "access_token" => access,
               "refresh_token" => refresh,
               "token_type" => "Bearer",
               "expires_in" => 3600,
               "scope" => "mcp:read"
             } = body

      assert access != refresh
      assert Conn.get_resp_header(response, "cache-control") == ["no-store"]
      assert Conn.get_resp_header(response, "pragma") == ["no-cache"]

      assert {:ok, claims} = Verifier.verify(access, server)

      assert %{
               "iss" => "https://auth.example.test",
               "sub" => "ada",
               "client_id" => ^client_id,
               "scope" => "mcp:read",
               "aud" => "https://mcp.example.test/mcp",
               "role" => "admin",
               "iat" => iat,
               "exp" => exp
             } = claims

      assert exp - iat == 3600
      assert {:error, :unknown_token} = Verifier.verify(refresh, server)
      assert {:error, :unknown_token} = Verifier.verify(code, server)
    end

    test "exchanges a code when the authorization defaulted to a single redirect URI", %{
      server: server,
      client_id: client_id
    } do
      for redirect <- [%{}, %{"redirect_uri" => @callback_uri}] do
        {params, verifier} = authorization_params(client_id)
        started = authorize(server, Map.delete(params, "redirect_uri"))
        assert started.status == 200

        assert {:ok, approved} =
                 AuthorizationServer.approve(browser(started), server, started.resp_body,
                   subject: "ada"
                 )

        assert %{"code" => code} = redirect_query(approved)

        exchange = %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => verifier,
          "client_id" => client_id
        }

        assert {400, %{"error" => "invalid_grant"}, _conn} =
                 token(server, Map.put(exchange, "redirect_uri", @callback_uri <> "/other"))

        assert {200, %{"access_token" => access}, _conn} =
                 token(server, Map.merge(exchange, redirect))

        assert {:ok, %{"sub" => "ada", "scope" => "mcp:read"}} = Verifier.verify(access, server)
      end
    end

    test "approve may narrow the scopes", %{server: server, client_id: client_id} do
      {code, verifier, _query} =
        code(server, client_id, %{"scope" => "mcp:read mcp:write"},
          subject: "ada",
          scopes: ["mcp:read"]
        )

      assert {200, %{"scope" => "mcp:read"}, _conn} =
               token(server, %{
                 "grant_type" => "authorization_code",
                 "code" => code,
                 "code_verifier" => verifier,
                 "client_id" => client_id,
                 "redirect_uri" => @callback_uri
               })
    end

    test "refuses a wrong verifier, redirect URI, client, or resource", %{
      server: server,
      client_id: client_id
    } do
      other_client = public_client(server)

      for {change, error} <- [
            {%{"code_verifier" => PKCE.verifier()}, "invalid_grant"},
            {%{"code_verifier" => "too-short"}, "invalid_grant"},
            {%{"redirect_uri" => "https://client.example.test/other"}, "invalid_grant"},
            {%{"client_id" => other_client}, "invalid_grant"},
            {%{"resource" => "https://other.example.test/mcp"}, "invalid_target"},
            {%{"code" => "unknown"}, "invalid_grant"}
          ] do
        {code, verifier, _query} = code(server, client_id)

        params =
          Map.merge(
            %{
              "grant_type" => "authorization_code",
              "code" => code,
              "code_verifier" => verifier,
              "client_id" => client_id,
              "redirect_uri" => @callback_uri
            },
            change
          )

        assert {400, %{"error" => ^error}, _conn} = token(server, params), inspect(change)
      end
    end

    test "a code works once, and its second use revokes the tokens it produced", %{
      server: server,
      client_id: client_id
    } do
      {code, verifier, _query} = code(server, client_id)

      params = %{
        "grant_type" => "authorization_code",
        "code" => code,
        "code_verifier" => verifier,
        "client_id" => client_id,
        "redirect_uri" => @callback_uri
      }

      assert {200, %{"access_token" => access, "refresh_token" => refresh}, _conn} =
               token(server, params)

      assert {:ok, _claims} = Verifier.verify(access, server)

      assert {400, %{"error" => "invalid_grant"}, _conn} = token(server, params)
      assert {:error, :unknown_token} = Verifier.verify(access, server)

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => client_id
               })
    end

    test "a code expires" do
      {clock, clock_fun} = fake_clock()
      server = start_server(clock: clock_fun, code_ttl: 10)
      client_id = public_client(server)
      {code, verifier, _query} = code(server, client_id)
      advance(clock, 10)

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{
                 "grant_type" => "authorization_code",
                 "code" => code,
                 "code_verifier" => verifier,
                 "client_id" => client_id,
                 "redirect_uri" => @callback_uri
               })
    end

    test "refuses malformed requests", %{server: server, client_id: client_id} do
      assert {400, %{"error" => "invalid_request"}, _conn} =
               token(server, %{"client_id" => client_id})

      assert {400, %{"error" => "unsupported_grant_type"}, _conn} =
               token(server, %{"grant_type" => "password", "client_id" => client_id})

      assert {400, %{"error" => "invalid_request"}, _conn} =
               token(server, %{"grant_type" => "authorization_code", "client_id" => client_id})

      repeated =
        conn(
          :post,
          "/token",
          "grant_type=authorization_code&client_id=#{client_id}&code=a&code=b"
        )
        |> Conn.put_req_header("content-type", "application/x-www-form-urlencoded")

      assert %{"error" => "invalid_request", "error_description" => "code appears more than once"} =
               JSON.decode!(call(server, repeated).resp_body)

      json =
        conn(:post, "/token", "{}") |> Conn.put_req_header("content-type", "application/json")

      assert call(server, json).status == 400
      assert call(server, conn(:get, "/token")).status == 405
    end

    test "a body parsed by Plug.Parsers is accepted", %{server: server, client_id: client_id} do
      {code, verifier, _query} = code(server, client_id)

      parsed =
        conn(:post, "/token", %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => verifier,
          "client_id" => client_id,
          "redirect_uri" => @callback_uri
        })

      assert call(server, parsed).status == 200
    end
  end

  describe "client authentication" do
    test "client_secret_basic and client_secret_post" do
      server = start_server()

      for method <- ["client_secret_basic", "client_secret_post"] do
        {201, %{"client_id" => id, "client_secret" => secret}} =
          register(server, %{
            "redirect_uris" => [@callback_uri],
            "token_endpoint_auth_method" => method
          })

        {code, verifier, _query} = code(server, id)

        base = %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => verifier,
          "redirect_uri" => @callback_uri
        }

        {params, headers} =
          case method do
            "client_secret_basic" ->
              {base, [basic(id, secret)]}

            "client_secret_post" ->
              {Map.merge(base, %{"client_id" => id, "client_secret" => secret}), []}
          end

        assert {200, %{"access_token" => _access}, _conn} = token(server, params, headers), method
      end
    end

    test "failures are 401 invalid_client, with a Basic challenge when Basic was used" do
      server = start_server()

      {201, %{"client_id" => id, "client_secret" => secret}} =
        register(server, %{"redirect_uris" => [@callback_uri]})

      public = public_client(server)
      grant = %{"grant_type" => "refresh_token", "refresh_token" => "x"}

      assert {401, %{"error" => "invalid_client"}, conn} =
               token(server, grant, [basic(id, "wrong")])

      assert Conn.get_resp_header(conn, "www-authenticate") == [~s(Basic realm="oauth")]

      assert {401, %{"error" => "invalid_client"}, conn} =
               token(server, Map.merge(grant, %{"client_id" => id}))

      assert Conn.get_resp_header(conn, "www-authenticate") == []

      assert {401, %{"error" => "invalid_client"}, _conn} =
               token(server, Map.merge(grant, %{"client_id" => id, "client_secret" => secret}))

      assert {401, %{"error" => "invalid_client"}, _conn} =
               token(
                 server,
                 Map.merge(grant, %{"client_id" => public, "client_secret" => secret})
               )

      assert {401, %{"error" => "invalid_client"}, _conn} = token(server, grant)

      assert {401, %{"error" => "invalid_client"}, _conn} =
               token(server, Map.merge(grant, %{"client_id" => "unknown"}))

      assert {401, %{"error" => "invalid_client"}, _conn} =
               token(server, grant, [{"authorization", "Basic !!"}])

      assert {400, %{"error" => "invalid_request"}, _conn} =
               token(server, Map.merge(grant, %{"client_secret" => secret}), [basic(id, secret)])

      assert {400, %{"error" => "invalid_request"}, _conn} =
               token(server, Map.merge(grant, %{"client_id" => public}), [basic(id, secret)])
    end

    test "a configured confidential client" do
      server =
        start_server(
          clients: [
            %{
              "client_id" => "claude-code",
              "client_secret" => "a-long-enough-secret",
              "redirect_uris" => ["http://localhost/callback"],
              "grant_types" => ["authorization_code", "refresh_token"],
              "client_name" => "Claude Code"
            }
          ]
        )

      {code, verifier, _query} =
        code(server, "claude-code", %{"redirect_uri" => "http://localhost:41234/callback"})

      assert {200, %{"refresh_token" => _refresh}, _conn} =
               token(
                 server,
                 %{
                   "grant_type" => "authorization_code",
                   "code" => code,
                   "code_verifier" => verifier,
                   "redirect_uri" => "http://localhost:41234/callback"
                 },
                 [basic("claude-code", "a-long-enough-secret")]
               )
    end
  end

  describe "the refresh_token grant" do
    setup do
      server = start_server()
      %{server: server, client_id: public_client(server)}
    end

    test "rotates the refresh token and preserves the approved scopes", %{
      server: server,
      client_id: client_id
    } do
      %{"access_token" => access, "refresh_token" => refresh} =
        tokens(server, client_id, %{"scope" => "mcp:read mcp:write"})

      assert {200,
              %{"access_token" => access2, "refresh_token" => refresh2, "scope" => "mcp:read"},
              _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => client_id,
                 "scope" => "mcp:read"
               })

      assert refresh2 != refresh
      assert {:ok, %{"scope" => "mcp:read"}} = Verifier.verify(access2, server)
      assert {:ok, _claims} = Verifier.verify(access, server)

      rotated = %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh2,
        "client_id" => client_id
      }

      assert {400, %{"error" => "invalid_scope"}, _conn} =
               token(server, Map.put(rotated, "scope", "mcp:admin"))

      assert {200,
              %{"access_token" => access3, "refresh_token" => refresh3, "scope" => "mcp:write"},
              _conn} = token(server, Map.put(rotated, "scope", "mcp:write"))

      assert {:ok, %{"scope" => "mcp:write"}} = Verifier.verify(access3, server)

      assert {200, %{"scope" => "mcp:read mcp:write"}, _conn} =
               token(server, %{rotated | "refresh_token" => refresh3})
    end

    test "a reused refresh token revokes the family", %{server: server, client_id: client_id} do
      %{"refresh_token" => refresh} = tokens(server, client_id)

      grant = %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh,
        "client_id" => client_id
      }

      assert {200, %{"access_token" => access2, "refresh_token" => refresh2}, _conn} =
               token(server, grant)

      assert {400, %{"error" => "invalid_grant"}, _conn} = token(server, grant)
      assert {:error, :unknown_token} = Verifier.verify(access2, server)

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{grant | "refresh_token" => refresh2})
    end

    test "other clients' and access tokens are refused", %{server: server, client_id: client_id} do
      %{"access_token" => access, "refresh_token" => refresh} = tokens(server, client_id)
      other = public_client(server)

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => other
               })

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => access,
                 "client_id" => client_id
               })

      assert {400, %{"error" => "invalid_target"}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => client_id,
                 "resource" => "https://x.example.test"
               })

      # None of the refused attempts consumed the refresh token.
      assert {200, %{"refresh_token" => _rotated}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => client_id
               })
    end

    test "a client registered without the refresh grant gets no refresh token", %{server: server} do
      client_id = public_client(server, %{"grant_types" => ["authorization_code"]})
      body = tokens(server, client_id)
      refute Map.has_key?(body, "refresh_token")

      assert {400, %{"error" => "unauthorized_client"}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => "x",
                 "client_id" => client_id
               })
    end

    test "refresh_tokens: false issues none" do
      server = start_server(refresh_tokens: false)
      body = tokens(server, public_client(server))
      refute Map.has_key?(body, "refresh_token")
    end

    test "a refresh token expires" do
      {clock, clock_fun} = fake_clock()
      server = start_server(clock: clock_fun, refresh_token_ttl: 100)
      client_id = public_client(server)
      %{"refresh_token" => refresh} = tokens(server, client_id)
      advance(clock, 100)

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => client_id
               })
    end
  end

  test "code and refresh exchanges can retry after a failed read or write" do
    server = use_transient_store(start_server())
    client_id = public_client(server)
    {code, verifier, _query} = code(server, client_id)

    %{"access_token" => access, "refresh_token" => refresh} =
      assert_exchange_retry(server, %{
        "grant_type" => "authorization_code",
        "code" => code,
        "code_verifier" => verifier,
        "client_id" => client_id,
        "redirect_uri" => @callback_uri
      })

    %{"access_token" => rotated_access} =
      assert_exchange_retry(server, %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh,
        "client_id" => client_id
      })

    assert {:ok, _claims} = Verifier.verify(access, server)
    assert {:ok, _claims} = Verifier.verify(rotated_access, server)
  end

  test "a failed access token read returns 503 and leaves the token usable" do
    server = use_transient_store(start_server())
    %{"access_token" => access} = tokens(server, public_client(server))
    bearer = [resource: resource(), verifier: {Verifier, server}]
    opts = Bearer.init(bearer)
    authorization = "Bearer " <> access
    request = Conn.put_req_header(conn(:post, "/mcp"), "authorization", authorization)

    :ok = TransientStore.fail_next(:get_grant)
    unavailable = Bearer.call(request, opts)
    assert unavailable.status == 503
    assert unavailable.halted
    assert Conn.get_resp_header(unavailable, "www-authenticate") == []
    assert JSON.decode!(unavailable.resp_body) == %{"error" => "temporarily_unavailable"}

    assert %{mcp_auth: %{principal: "ada"}} = Bearer.call(request, opts).assigns

    native =
      Native.init(
        [metadata: [resource: resource(), authorization_servers: [issuer()]], bearer: bearer],
        %{path: "/mcp"}
      )

    request = %Request{
      method: "POST",
      path: "/mcp",
      headers: [{"authorization", authorization}],
      body: ""
    }

    :ok = TransientStore.fail_next(:get_grant)
    assert {:response, %Response{status: 503, headers: headers}} = Native.check(request, native)
    refute List.keymember?(headers, "www-authenticate", 0)
    assert {:ok, %{principal: "ada"}} = Native.check(request, native)
  end

  describe "revocation" do
    setup do
      server = start_server()
      %{server: server, client_id: public_client(server)}
    end

    test "revoking a live refresh token revokes the family after rotation", %{
      server: server,
      client_id: client_id
    } do
      %{"access_token" => access, "refresh_token" => refresh} = tokens(server, client_id)

      refresh_request = %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh,
        "client_id" => client_id
      }

      assert {200, %{"access_token" => rotated_access, "refresh_token" => rotated_refresh}, _conn} =
               token(server, refresh_request)

      assert revoke(server, %{"token" => refresh, "client_id" => client_id}) == 200
      assert {:error, :unknown_token} = Verifier.verify(access, server)
      assert {:error, :unknown_token} = Verifier.verify(rotated_access, server)

      assert {400, %{"error" => "invalid_grant"}, _conn} =
               token(server, %{refresh_request | "refresh_token" => rotated_refresh})
    end

    test "revoking an expired refresh token leaves its replacement usable before and after cleanup" do
      {clock, clock_fun} = fake_clock()
      server = start_server(clock: clock_fun, refresh_token_ttl: 10)
      client_id = public_client(server)
      %{"refresh_token" => refresh} = tokens(server, client_id)

      refresh_request = %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh,
        "client_id" => client_id
      }

      advance(clock, 5)

      assert {200, %{"access_token" => access, "refresh_token" => rotated_refresh}, _conn} =
               token(server, refresh_request)

      advance(clock, 5)
      key = Secret.hash(refresh)
      assert {:ok, %{expires_at: expires_at}} = Store.get_grant(server.store, key)
      assert expires_at == AuthorizationServer.now(server)

      revoke_request = %{"token" => refresh, "client_id" => client_id}
      assert revoke(server, revoke_request) == 200
      assert {:ok, _claims} = Verifier.verify(access, server)

      assert :ok = Store.delete_grant(server.store, key)
      assert revoke(server, revoke_request) == 200
      assert {:ok, _claims} = Verifier.verify(access, server)

      assert {200, %{"access_token" => _access}, _conn} =
               token(server, %{refresh_request | "refresh_token" => rotated_refresh})
    end

    test "revoking an access token revokes only it", %{server: server, client_id: client_id} do
      %{"access_token" => access, "refresh_token" => refresh} = tokens(server, client_id)

      assert revoke(server, %{
               "token" => access,
               "token_type_hint" => "access_token",
               "client_id" => client_id
             }) == 200

      assert {:error, :unknown_token} = Verifier.verify(access, server)

      assert {200, _body, _conn} =
               token(server, %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => refresh,
                 "client_id" => client_id
               })
    end

    test "another client's token is left alone, and unknown tokens get 200", %{
      server: server,
      client_id: client_id
    } do
      %{"access_token" => access} = tokens(server, client_id)
      other = public_client(server)
      assert revoke(server, %{"token" => access, "client_id" => other}) == 200
      assert {:ok, _claims} = Verifier.verify(access, server)
      assert revoke(server, %{"token" => "unknown", "client_id" => client_id}) == 200
    end

    test "a failed grant lookup leaves revocation retryable", %{
      server: server,
      client_id: client_id
    } do
      server = use_transient_store(server)
      %{"access_token" => access, "refresh_token" => refresh} = tokens(server, client_id)
      params = %{"token" => refresh, "client_id" => client_id}

      :ok = TransientStore.fail_next(:get_grant)
      assert revoke(server, params) == 503
      assert {:ok, _claims} = Verifier.verify(access, server)

      assert revoke(server, params) == 200
      assert {:error, :unknown_token} = Verifier.verify(access, server)
    end

    test "requires client authentication and a token", %{server: server, client_id: client_id} do
      assert revoke(server, %{"token" => "x"}) == 401
      assert revoke(server, %{"client_id" => client_id}) == 400
    end
  end

  defp use_transient_store(%{store: {Memory, store}} = server),
    do: %{server | store: {TransientStore, store}}

  defp assert_exchange_retry(server, params) do
    for operation <- [:get_grant, :exchange_grant] do
      :ok = TransientStore.fail_next(operation)
      assert {503, %{"error" => "temporarily_unavailable"}, _conn} = token(server, params)
    end

    assert {200, body, _conn} = token(server, params)
    body
  end
end
