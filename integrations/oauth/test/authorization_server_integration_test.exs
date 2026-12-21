defmodule Snodo.OAuth.AuthorizationServerIntegrationTest do
  use ExUnit.Case, async: true

  alias Plug.Conn
  alias Snodo.Client
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Plug, as: AuthorizationPlug
  alias Snodo.OAuth.AuthorizationServer.Store.Memory
  alias Snodo.OAuth.AuthorizationServer.Verifier
  alias Snodo.OAuth.Client, as: OAuthClient
  alias Snodo.Server.Executor
  alias SnodoTest.AuthorizationServerHelpers, as: Helpers
  alias SnodoTest.FakeOAuth
  alias SnodoTest.OAuthFixtures.Endpoint, as: ResourceEndpoint

  defmodule IdentityTool do
    @moduledoc false
    use Snodo.Tool, name: "read_identity"

    @impl true
    def call(_arguments, %{auth: auth}) do
      {:ok,
       Snodo.Result.structured(%{
         "principal" => auth.principal,
         "scopes" => auth.scopes,
         "role" => auth.claims["role"],
         "client_id" => auth.claims["client_id"]
       })}
    end
  end

  defmodule Endpoint do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(config), do: config

    @impl true
    def call(%Conn{method: "POST", request_path: "/consent"} = conn, config) do
      {server, _resource} = Agent.get(config, & &1)
      {:ok, body, conn} = Conn.read_body(conn)
      %{"request_id" => request_id} = URI.decode_query(body)

      {:ok, conn} =
        AuthorizationServer.approve(conn, server, request_id,
          subject: "ada",
          claims: %{"role" => "reader"}
        )

      conn
    end

    def call(conn, config) do
      {server, resource} = Agent.get(config, & &1)

      conn
      |> AuthorizationPlug.call(server)
      |> ResourceEndpoint.call(resource)
    end
  end

  defmodule MetadataEndpoint do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(
          %Conn{method: "GET", request_path: "/client.json"} = conn,
          {owner, cache_control, respond}
        ) do
      send(owner, :client_metadata_fetched)

      document = %{
        "client_id" => Conn.request_url(conn),
        "client_name" => "metadata-reader",
        "redirect_uris" => ["http://127.0.0.1/callback"],
        "token_endpoint_auth_method" => "none"
      }

      {status, body} = respond.(document)

      conn
      |> Conn.put_resp_content_type("application/json")
      |> Conn.put_resp_header("cache-control", cache_control)
      |> send_document(status, body)
    end

    def call(conn, _opts), do: Conn.send_resp(conn, 404, "")

    defp send_document(conn, status, {:chunked, chunks}) do
      Enum.reduce_while(chunks, Conn.send_chunked(conn, status), fn chunk, conn ->
        case Conn.chunk(conn, chunk) do
          {:ok, conn} -> {:cont, conn}
          {:error, _reason} -> {:halt, conn}
        end
      end)
    end

    defp send_document(conn, status, document),
      do: Conn.send_resp(conn, status, JSON.encode!(document))
  end

  test "Bandit accepts a chunked registration of exactly the configured size" do
    store = start_supervised!({Memory, []})
    body = JSON.encode!(%{"redirect_uris" => ["https://client.example.test/callback"]})
    {issuer, _resource} = listen(store, max_body_bytes: byte_size(body) + 1)
    url = String.to_charlist(issuer <> "/register")

    chunk = fn
      [first | rest] -> {:ok, first, rest}
      [] -> :eof
    end

    for {padding, status} <- [{" ", 201}, {"  ", 400}] do
      request = {url, [], ~c"application/json", {:chunkify, chunk, [body, padding]}}

      assert {:ok, {{_version, ^status, _message}, _headers, _response}} =
               :httpc.request(:post, request, [timeout: 5_000], body_format: :binary)
    end
  end

  test "a dynamically registered client calls a protected tool with the approved identity" do
    store = start_supervised!({Memory, []})
    {issuer, resource} = listen(store)

    {oauth, client} = connect(issuer, resource)
    client_id = read_identity(client)

    redirect_uri = OAuthClient.redirect_uri(oauth)

    assert {:ok,
            %AuthorizationServer.Client{
              source: :registration,
              token_endpoint_auth_method: "none",
              redirect_uris: [^redirect_uri]
            }} = Memory.get_client(store, client_id)
  end

  test "a pre-registered confidential client calls a protected tool with the approved identity" do
    store = start_supervised!({Memory, []})
    client_id = "configured-reader"
    secret = "test-client-secret"

    {issuer, resource} =
      listen(store,
        registration: false,
        clients: [
          %{
            "client_id" => client_id,
            "client_secret" => secret,
            "redirect_uris" => ["http://127.0.0.1/callback"],
            "token_endpoint_auth_method" => "client_secret_basic"
          }
        ]
      )

    {_oauth, client} = connect(issuer, resource, client_id: client_id, client_secret: secret)
    assert read_identity(client) == client_id
  end

  test "a client ID metadata document is cached until its advertised expiry" do
    {clock, clock_fun} = Helpers.fake_clock(System.os_time(:second))
    max_age = 120

    {issuer, resource, client_id, store} =
      listen_with_metadata("max-age=#{max_age}", clock: clock_fun)

    {_oauth, client} = connect(issuer, resource, client_id: client_id)
    assert read_identity(client) == client_id

    assert_received :client_metadata_fetched
    refute_received :client_metadata_fetched

    assert {:ok,
            %AuthorizationServer.Client{
              source: :metadata_document,
              client_name: "metadata-reader",
              issued_at: issued_at,
              expires_at: expires_at
            }} = Memory.get_client(store, client_id)

    assert expires_at - issued_at == max_age

    :ok = Helpers.advance(clock, max_age)
    {_fresh_oauth, fresh_client} = connect(issuer, resource, client_id: client_id)
    assert read_identity(fresh_client) == client_id

    assert_received :client_metadata_fetched
    refute_received :client_metadata_fetched

    assert {:ok, %AuthorizationServer.Client{issued_at: ^expires_at, expires_at: new_expiry}} =
             Memory.get_client(store, client_id)

    assert new_expiry == expires_at + max_age
  end

  test "no-store prevents caching a client ID metadata document" do
    {issuer, resource, client_id, store} = listen_with_metadata("max-age=120, no-store")

    {_oauth, client} = connect(issuer, resource, client_id: client_id)
    assert read_identity(client) == client_id

    assert_received :client_metadata_fetched
    assert_received :client_metadata_fetched
    refute_received :client_metadata_fetched
    assert :error = Memory.get_client(store, client_id)
  end

  test "authorization rejects a metadata document whose client ID differs from its URL" do
    advertised_id = "https://client.example.test/other.json"

    store =
      assert_metadata_refused(
        &{200, Map.put(&1, "client_id", advertised_id)},
        "the document's client_id does not equal its URL"
      )

    assert :error = Memory.get_client(store, advertised_id)
  end

  test "authorization rejects a metadata document with confidential client authentication" do
    assert_metadata_refused(
      &{200, Map.put(&1, "token_endpoint_auth_method", "client_secret_basic")},
      ~s(must use token_endpoint_auth_method "none")
    )
  end

  test "authorization rejects a metadata document above the default body limit" do
    assert_metadata_refused(
      &{200, Map.put(&1, "padding", String.duplicate("x", 5_120))},
      "the document is larger than 5120 bytes"
    )
  end

  test "authorization accepts a chunked document at the body limit with the original hostname" do
    {issuer, resource, client_id, _store} =
      listen_with_metadata("max-age=120",
        document_host: "localhost",
        document_response: &chunked_document(&1, 5_120)
      )

    {_oauth, client} = connect(issuer, resource, client_id: client_id)
    assert read_identity(client) == client_id
  end

  test "authorization applies the body limit across metadata response chunks" do
    assert_metadata_refused(
      &chunked_document(&1, 5_121),
      "the document is larger than 5120 bytes"
    )
  end

  test "authorization rejects an unsuccessful metadata response" do
    assert_metadata_refused(&{503, &1}, "the document request returned HTTP 503")
  end

  defp chunked_document(document, size) do
    base_size = byte_size(JSON.encode!(Map.put(document, "padding", "")))
    document = Map.put(document, "padding", String.duplicate("x", size - base_size))
    <<first::binary-size(4096), rest::binary>> = JSON.encode!(document)
    {200, {:chunked, [first, rest]}}
  end

  defp assert_metadata_refused(respond, reason) do
    {issuer, resource, client_id, store} =
      listen_with_metadata("max-age=120", document_response: respond)

    {params, _verifier} =
      Helpers.authorization_params(client_id, %{
        "redirect_uri" => "http://127.0.0.1/callback",
        "resource" => resource
      })

    url = issuer <> "/authorize?" <> URI.encode_query(params)
    options = [autoredirect: false, timeout: 5_000]

    assert {:ok, {{_version, 400, _reason}, headers, body}} =
             :httpc.request(:get, {String.to_charlist(url), []}, options, body_format: :binary)

    assert body =~ reason
    refute List.keymember?(headers, ~c"location", 0)
    assert_received :client_metadata_fetched
    assert :error = Memory.get_client(store, client_id)
    store
  end

  defp listen_with_metadata(cache_control, opts \\ []) do
    {respond, opts} = Keyword.pop(opts, :document_response, &{200, &1})
    {host, opts} = Keyword.pop(opts, :document_host, "127.0.0.1")
    store = start_supervised!({Memory, []})

    listener =
      start_supervised!(
        {Bandit,
         plug: {MetadataEndpoint, {self(), cache_control, respond}},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: MetadataEndpoint
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

    # Pass the loopback document URL as the explicit client ID to exercise
    # metadata resolution on the authorization server.
    client_id = "http://#{host}:#{port}/client.json"

    metadata_opts = [
      registration: false,
      client_metadata_documents: [allow_private_addresses: true]
    ]

    {issuer, resource} = listen(store, Keyword.merge(metadata_opts, opts))

    {issuer, resource, client_id, store}
  end

  defp connect(issuer, resource, opts \\ []) do
    oauth_opts = [
      resource: resource,
      authorize: &approve_in_browser(&1, issuer),
      authorization_timeout: 5_000
    ]

    oauth = start_supervised!({OAuthClient, Keyword.merge(oauth_opts, opts)}, id: make_ref())

    assert {:ok, client} =
             Client.connect({:http, resource},
               protocol: "2026-07-28",
               token_provider: {OAuthClient, oauth},
               timeout: 5_000
             )

    on_exit(fn -> Client.close(client) end)
    {oauth, client}
  end

  defp read_identity(client) do
    assert {:ok,
            %{
              "structuredContent" => %{
                "principal" => "ada",
                "scopes" => ["mcp:read"],
                "role" => "reader",
                "client_id" => client_id
              }
            }} = Client.call_tool(client, "read_identity", %{})

    client_id
  end

  defp listen(store, opts \\ []) do
    executor = start_supervised!({Executor, []})

    runtime =
      Snodo.Server.Runtime.new(
        router: Snodo.Router.register_tool(Snodo.Router.new(), IdentityTool),
        protocols: [Snodo.Protocol.V2026_07_28],
        server_info: %{"name" => "oauth-flow", "version" => "0.1.0"},
        capabilities: %{"tools" => %{}}
      )

    # Building issuer and resource metadata requires the port Bandit assigns.
    config = start_supervised!({Agent, fn -> nil end})

    listener =
      start_supervised!(
        {Bandit, plug: {Endpoint, config}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    issuer = "http://127.0.0.1:#{port}"
    resource = issuer <> "/mcp"
    scopes = ["mcp:read"]

    server_opts = [
      issuer: issuer,
      resources: [resource],
      scopes_supported: scopes,
      store: {Memory, store},
      consent: fn conn, request -> Conn.send_resp(conn, 200, request.id) end
    ]

    server = AuthorizationServer.new(Keyword.merge(server_opts, opts))

    endpoint =
      ResourceEndpoint.init(
        metadata: [resource: resource, authorization_servers: [issuer], scopes_supported: scopes],
        bearer: [resource: resource, verifier: {Verifier, server}, required_scopes: scopes],
        runtime: runtime,
        executor: executor
      )

    :ok = Agent.update(config, fn _ -> {AuthorizationPlug.init(server), endpoint} end)
    {issuer, resource}
  end

  defp approve_in_browser(url, issuer) do
    options = [autoredirect: false, timeout: 5_000]

    assert {:ok, {{_version, 200, _reason}, headers, request_id}} =
             :httpc.request(:get, {String.to_charlist(url), []}, options, body_format: :binary)

    {~c"set-cookie", set_cookie} = List.keyfind(headers, ~c"set-cookie", 0)
    [cookie | attributes] = set_cookie |> List.to_string() |> String.split("; ")
    assert "path=/" in attributes

    approval = {
      String.to_charlist(issuer <> "/consent"),
      [{~c"cookie", String.to_charlist(cookie)}],
      ~c"application/x-www-form-urlencoded",
      URI.encode_query(%{"request_id" => request_id})
    }

    assert {:ok, {{_version, 302, _reason}, redirect_headers, _body}} =
             :httpc.request(:post, approval, options, body_format: :binary)

    {~c"location", location} = List.keyfind(redirect_headers, ~c"location", 0)
    FakeOAuth.follow(List.to_string(location))
  end
end
