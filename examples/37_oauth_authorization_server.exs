# Run from integrations/oauth with mix run ../../examples/37_oauth_authorization_server.exs.
defmodule Examples.EmbeddedOAuth.Server do
  @moduledoc false
  use Snodo.Server, name: "embedded-oauth-example", version: "1.0.0"

  tool "whoami", description: "Reports the approved identity" do
    @impl true
    def call(_arguments, %{auth: auth}) do
      {:ok,
       Snodo.Result.structured(%{
         "principal" => auth.principal,
         "scopes" => auth.scopes,
         "role" => auth.claims["role"]
       })}
    end
  end
end

defmodule Examples.EmbeddedOAuth.Endpoint do
  @moduledoc false
  @behaviour Plug

  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.ResourceServer.Bearer
  alias Snodo.OAuth.ResourceServer.Metadata

  @impl true
  def init(config), do: config

  @impl true
  def call(conn, config) do
    plugs = Agent.get(config, & &1)

    conn
    |> AuthorizationServer.Plug.call(plugs.server)
    |> Metadata.call(plugs.metadata)
    |> Bearer.call(plugs.bearer)
    |> Snodo.Transport.Plug.call(plugs.transport)
  end
end

defmodule Examples.EmbeddedOAuth.Runner do
  @moduledoc false

  alias Examples.EmbeddedOAuth.Endpoint
  alias Examples.EmbeddedOAuth.Server
  alias Snodo.Client
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Store.Memory
  alias Snodo.OAuth.Client, as: OAuthClient
  alias Snodo.OAuth.ResourceServer.Bearer
  alias Snodo.OAuth.ResourceServer.Metadata

  @scopes ["mcp:read"]
  @timeout 5_000

  def run(["--check"]) do
    exercise_flow()
    IO.puts("37_oauth_authorization_server: ok")
  end

  def run([]) do
    if IO.gets("Let the demo client read the local example as ada? [y/N] ") in ["y\n", "Y\n"] do
      identity = exercise_flow()
      IO.puts("The protected tool returned #{JSON.encode!(identity)}")
    else
      IO.puts("Authorization declined.")
    end
  end

  def run(_arguments),
    do: raise("usage: mix run ../../examples/37_oauth_authorization_server.exs [--check]")

  defp exercise_flow do
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)

    try do
      client_id = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      resource = listen(supervisor, client_id)

      {:ok, oauth} =
        Supervisor.start_child(
          supervisor,
          {OAuthClient,
           resource: resource,
           client_id: client_id,
           authorize: &follow_redirect/1,
           authorization_timeout: @timeout}
        )

      {:ok, client} =
        Client.connect({:http, resource},
          protocol: "2026-07-28",
          token_provider: {OAuthClient, oauth},
          timeout: @timeout
        )

      try do
        {:ok, %{"structuredContent" => identity}} = Client.call_tool(client, "whoami")
        %{"principal" => "ada", "scopes" => ["mcp:read"], "role" => "reader"} = identity
        identity
      after
        Client.close(client)
      end
    after
      Supervisor.stop(supervisor)
    end
  end

  defp listen(supervisor, client_id) do
    {:ok, store} = Supervisor.start_child(supervisor, {Memory, []})
    {:ok, executor} = Supervisor.start_child(supervisor, {Snodo.Server.Executor, []})
    {:ok, config} = Supervisor.start_child(supervisor, {Agent, fn -> nil end})

    {:ok, listener} =
      Supervisor.start_child(
        supervisor,
        {Bandit, plug: {Endpoint, config}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    issuer = "http://127.0.0.1:#{port}"
    resource = issuer <> "/mcp"

    server =
      AuthorizationServer.new(
        issuer: issuer,
        resources: [resource],
        scopes_supported: @scopes,
        store: {Memory, store},
        registration: false,
        clients: [
          %{
            "client_id" => client_id,
            "redirect_uris" => ["http://127.0.0.1/callback"],
            "token_endpoint_auth_method" => "none"
          }
        ],
        consent: &approve_demo_user(&1, &2, config)
      )

    plugs = %{
      server: server,
      metadata:
        Metadata.init(
          resource: resource,
          authorization_servers: [issuer],
          scopes_supported: @scopes
        ),
      bearer:
        Bearer.init(
          resource: resource,
          verifier: {AuthorizationServer.Verifier, server},
          required_scopes: @scopes
        ),
      transport: Snodo.Transport.Plug.init(runtime: Server.runtime(), executor: executor)
    }

    :ok = Agent.update(config, fn _ -> plugs end)
    resource
  end

  # Interactive mode asks for approval before starting this loopback demo.
  # Check mode simulates approval for its preconfigured client and demo user.
  # The README describes the browser consent flow for applications.
  defp approve_demo_user(conn, request, config) do
    %{server: server} = Agent.get(config, & &1)

    {:ok, conn} =
      AuthorizationServer.approve(conn, server, request,
        subject: "ada",
        claims: %{"role" => "reader"}
      )

    conn
  end

  defp follow_redirect(url) do
    request = {String.to_charlist(url), []}

    case :httpc.request(:get, request, [autoredirect: true, timeout: @timeout],
           body_format: :binary
         ) do
      {:ok, {{_version, 200, _reason}, _headers, _body}} -> :ok
      {:ok, {{_version, status, _reason}, _headers, _body}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end
end

Examples.EmbeddedOAuth.Runner.run(System.argv())
