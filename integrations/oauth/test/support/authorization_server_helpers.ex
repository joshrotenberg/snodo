defmodule SnodoTest.AuthorizationServerHelpers do
  @moduledoc false
  # Drives Snodo.OAuth.AuthorizationServer.Plug with Plug.Test in the test
  # process. The consent callback sends {:consent, request} to the test
  # process and answers 200 with the request ID, so a test can approve or
  # deny it the way an application's consent form would.

  import Plug.Test

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Plug, as: ASPlug
  alias Snodo.OAuth.AuthorizationServer.Store.Memory
  alias Snodo.OAuth.Client.PKCE

  @issuer "https://auth.example.test"
  @resource "https://mcp.example.test/mcp"

  def issuer, do: @issuer
  def resource, do: @resource

  @doc "A memory store and a server over it. `opts` override the defaults."
  def start_server(opts \\ []) do
    store = ExUnit.Callbacks.start_supervised!({Memory, []}, id: make_ref())

    AuthorizationServer.new(
      Keyword.merge(
        [
          issuer: @issuer,
          resources: [@resource],
          scopes_supported: ["mcp:read", "mcp:write"],
          store: {Memory, store},
          consent: &__MODULE__.consent/2
        ],
        opts
      )
    )
  end

  def consent(conn, request) do
    send(self(), {:consent, request})
    Conn.send_resp(conn, 200, request.id)
  end

  @doc "A fake clock: an agent holding Unix seconds, and the :clock option for it."
  def fake_clock(start \\ 1_800_000_000) do
    clock = ExUnit.Callbacks.start_supervised!({Agent, fn -> start end}, id: make_ref())
    {clock, fn -> Agent.get(clock, & &1) end}
  end

  def advance(clock, seconds), do: Agent.update(clock, &(&1 + seconds))

  def call(server, conn), do: ASPlug.call(conn, ASPlug.init(server))

  def register(server, metadata) do
    conn =
      conn(:post, "/register", JSON.encode!(metadata))
      |> Conn.put_req_header("content-type", "application/json")

    response = call(server, conn)
    {response.status, JSON.decode!(response.resp_body)}
  end

  @doc "Registers a public client with the refresh grant and returns its ID."
  def public_client(server, overrides \\ %{}) do
    {201, body} =
      register(
        server,
        Map.merge(
          %{
            "client_name" => "Test Client",
            "redirect_uris" => ["https://client.example.test/callback"],
            "token_endpoint_auth_method" => "none",
            "grant_types" => ["authorization_code", "refresh_token"]
          },
          overrides
        )
      )

    body["client_id"]
  end

  @doc "Authorization request parameters for `client_id` with a fresh PKCE pair."
  def authorization_params(client_id, overrides \\ %{}) do
    verifier = PKCE.verifier()

    params =
      Map.merge(
        %{
          "response_type" => "code",
          "client_id" => client_id,
          "redirect_uri" => "https://client.example.test/callback",
          "code_challenge" => PKCE.challenge(verifier),
          "code_challenge_method" => "S256",
          "state" => "xyz",
          "scope" => "mcp:read"
        },
        overrides
      )

    {params, verifier}
  end

  def authorize(server, params, cookie_conn \\ nil) do
    conn = conn(:get, "/authorize?" <> URI.encode_query(params))
    conn = if cookie_conn, do: recycle_cookies(conn, cookie_conn), else: conn
    call(server, conn)
  end

  @doc """
  Starts an authorization and approves it in the same browser. Returns the
  code, the PKCE verifier, and the redirect's query.
  """
  def code(server, client_id, overrides \\ %{}, approve_opts \\ [subject: "ada"]) do
    {params, verifier} = authorization_params(client_id, overrides)
    started = authorize(server, params)
    200 = started.status
    id = started.resp_body
    {:ok, approved} = AuthorizationServer.approve(browser(started), server, id, approve_opts)
    query = redirect_query(approved)
    {query["code"], verifier, query}
  end

  @doc "A new conn carrying the cookies `previous` set: the same browser."
  def browser(previous), do: recycle_cookies(conn(:post, "/consent"), previous)

  def redirect_query(conn) do
    302 = conn.status
    [location] = Conn.get_resp_header(conn, "location")
    query = URI.parse(location).query || ""
    URI.decode_query(query)
  end

  def location(conn) do
    [location] = Conn.get_resp_header(conn, "location")
    location
  end

  def token(server, params, headers \\ []) do
    conn =
      conn(:post, "/token", URI.encode_query(params))
      |> Conn.put_req_header("content-type", "application/x-www-form-urlencoded")

    conn =
      Enum.reduce(headers, conn, fn {name, value}, conn ->
        Conn.put_req_header(conn, name, value)
      end)

    response = call(server, conn)
    body = if response.resp_body == "", do: nil, else: JSON.decode!(response.resp_body)
    {response.status, body, response}
  end

  def revoke(server, params, headers \\ []) do
    conn =
      conn(:post, "/revoke", URI.encode_query(params))
      |> Conn.put_req_header("content-type", "application/x-www-form-urlencoded")

    conn =
      Enum.reduce(headers, conn, fn {name, value}, conn ->
        Conn.put_req_header(conn, name, value)
      end)

    call(server, conn).status
  end

  @doc "Exchanges a fresh code for tokens."
  def tokens(server, client_id, overrides \\ %{}) do
    {code, verifier, _query} = code(server, client_id, overrides)

    {200, body, _conn} =
      token(server, %{
        "grant_type" => "authorization_code",
        "code" => code,
        "code_verifier" => verifier,
        "client_id" => client_id,
        "redirect_uri" =>
          Map.get(overrides, "redirect_uri", "https://client.example.test/callback")
      })

    body
  end

  def basic(id, secret),
    do:
      {"authorization",
       "Basic " <> Base.encode64(URI.encode_www_form(id) <> ":" <> URI.encode_www_form(secret))}
end
