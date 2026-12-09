defmodule Snodo.OAuth.AuthorizationServer.Plug do
  @moduledoc """
  Serves the authorization server's endpoints.

  Takes a `Snodo.OAuth.AuthorizationServer` built with
  `Snodo.OAuth.AuthorizationServer.new/1`, or the same options. Requests to
  the configured paths are answered and halted; every other request passes
  through untouched, so the plug can sit at the front of a pipeline or a
  router:

  | Path (issuer at the host root) | Methods | Endpoint |
  |---|---|---|
  | `/.well-known/oauth-authorization-server` | `GET`, `HEAD` | Metadata (RFC 8414) |
  | `/authorize` | `GET` | Authorization request; calls the `:consent` callback |
  | `/token` | `POST` | Token request: `authorization_code` and `refresh_token` |
  | `/register` | `POST` | Dynamic client registration (RFC 7591), when enabled |
  | `/revoke` | `POST` | Token revocation (RFC 7009) |

  Put it before any body parser: it reads the form and JSON bodies itself,
  so it can refuse repeated parameters. A body that `Plug.Parsers` already
  parsed is accepted.

      defmodule MyApp.Router do
        use Plug.Router

        plug Snodo.OAuth.AuthorizationServer.Plug, MyApp.OAuth.server()
        plug Snodo.OAuth.ResourceServer.Metadata, MyApp.OAuth.resource_metadata()
        plug :match
        plug :dispatch

        post "/consent" do
          # authenticate the user, then:
          {:ok, conn} =
            Snodo.OAuth.AuthorizationServer.approve(
              conn,
              MyApp.OAuth.server(),
              conn.body_params["request_id"],
              subject: user.id
            )

          conn
        end
      end
  """

  @behaviour Plug

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Authorize
  alias Snodo.OAuth.AuthorizationServer.HTTP
  alias Snodo.OAuth.AuthorizationServer.Registration
  alias Snodo.OAuth.AuthorizationServer.Revocation
  alias Snodo.OAuth.AuthorizationServer.Token

  @impl true
  def init(%AuthorizationServer{} = server), do: server
  def init(opts) when is_list(opts), do: AuthorizationServer.new(opts)

  @impl true
  def call(%Conn{halted: true} = conn, _server), do: conn

  def call(%Conn{request_path: path} = conn, %AuthorizationServer{paths: paths} = server) do
    case Enum.find(paths, fn {_endpoint, endpoint_path} -> endpoint_path == path end) do
      {endpoint, _path} -> serve(endpoint, conn, server)
      nil -> conn
    end
  end

  defp serve(:metadata, %Conn{method: method} = conn, server) when method in ["GET", "HEAD"] do
    conn
    |> Conn.put_resp_content_type("application/json")
    |> Conn.send_resp(200, server.metadata_body)
    |> Conn.halt()
  end

  defp serve(:metadata, conn, _server), do: HTTP.method_not_allowed(conn, "GET, HEAD")

  defp serve(:authorize, %Conn{method: "GET"} = conn, server), do: Authorize.call(conn, server)
  defp serve(:authorize, conn, _server), do: HTTP.method_not_allowed(conn, "GET")

  defp serve(:register, conn, %AuthorizationServer{registration: false}),
    do: conn |> Conn.send_resp(404, "") |> Conn.halt()

  defp serve(endpoint, %Conn{method: "POST"} = conn, server) do
    case endpoint do
      :token -> Token.call(conn, server)
      :register -> Registration.call(conn, server)
      :revoke -> Revocation.call(conn, server)
    end
  end

  defp serve(_endpoint, conn, _server), do: HTTP.method_not_allowed(conn, "POST")
end
