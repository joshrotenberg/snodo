defmodule Snodo.OAuth.AuthorizationServer.Verifier do
  @moduledoc """
  Verifies access tokens issued by a `Snodo.OAuth.AuthorizationServer`, for
  a resource server in the same application.

  Give `Snodo.OAuth.ResourceServer.Bearer`, or the native listener's
  `Snodo.OAuth.ResourceServer.Native` gate, the server configuration as the
  verifier's options:

      plug Snodo.OAuth.ResourceServer.Bearer,
        resource: "https://mcp.example.com/mcp",
        verifier: {Snodo.OAuth.AuthorizationServer.Verifier, MyApp.OAuth.server()}

  The verifier looks the token's digest up in the store and returns its
  claims: `iss`, `sub`, `client_id`, `scope`, `aud` (the resource), `iat`,
  and `exp`, merged over the extra claims the application passed to
  `Snodo.OAuth.AuthorizationServer.approve/4`, which cannot replace them.
  `Bearer` then checks expiry, audience, and scopes as for any token, and
  the identity it assigns carries the extra claims under `:claims`:

      %{principal: "ada", client_id: "...", scopes: ["mcp:read"],
        claims: %{"sub" => "ada", "role" => "admin", ...}}

  A revoked token is gone from the store, so it fails at once.
  """

  @behaviour Snodo.OAuth.ResourceServer.Verifier

  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Grant
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store

  @impl true
  def verify(token, %AuthorizationServer{} = server) when is_binary(token) do
    case Store.get_grant(server.store, Secret.hash(token)) do
      {:ok, %Grant{type: :access} = grant} -> {:ok, claims(server, grant)}
      {:error, :unavailable} = error -> error
      _other -> {:error, :unknown_token}
    end
  end

  defp claims(server, %Grant{} = grant) do
    Map.merge(grant.claims, %{
      "iss" => server.issuer,
      "sub" => grant.subject,
      "client_id" => grant.client_id,
      "scope" => Enum.join(grant.scopes, " "),
      "aud" => grant.resource,
      "iat" => grant.issued_at,
      "exp" => grant.expires_at
    })
  end
end
