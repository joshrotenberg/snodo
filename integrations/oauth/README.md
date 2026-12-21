# OAuth 2.1 for snodo

`snodo_oauth` provides resource server plugs, an embeddable authorization
server, and client authorization flows for the
[MCP authorization specification](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization).

For HTTP servers, the resource-server side: the
protected resource metadata document (RFC 9728), bearer token extraction and
validation with audience binding (RFC 8707), the `WWW-Authenticate` challenges
that point a client at the metadata, and a `Snodo.Authorization` policy that
requires scopes per tool, prompt, or resource. The package supports both
`snodo_plug` and the native Streamable HTTP listener.

For `Snodo.Client`, the [client side](#client): `Snodo.OAuth.Client` obtains,
refreshes, and steps up the bearer token the HTTP transport sends, through
metadata discovery, client ID metadata documents or dynamic client
registration, the authorization code flow with PKCE, and the client
credentials grant. OAuth Client Credentials is a Stable MCP extension. See
[Extension maturity](https://hexdocs.pm/snodo/extensions.html#extension-maturity).

Applications that issue their own tokens can mount the embedded
[authorization server](#authorization-server). It serves discovery and
handles client registration, authorization codes, refresh, and revocation.

`snodo_oauth` depends on `plug` and `jose`. The `snodo` core stays free of
Hex dependencies.

## Install

<!-- x-release-please-start-version -->
```elixir
{:snodo_plug, "~> 0.5.0"},
{:snodo_oauth, "~> 0.5.0"},
{:bandit, "~> 1.13"}
```
<!-- x-release-please-end -->

## How the pieces fit

| Module | Role |
|---|---|
| `Snodo.OAuth.ResourceServer.Metadata` | A plug serving the RFC 9728 document at `/.well-known/oauth-protected-resource` or, for a resource with a path, at `/.well-known/oauth-protected-resource/<path>` |
| `Snodo.OAuth.ResourceServer.Bearer` | A plug that requires a valid bearer token on every request, sets the `:mcp_auth` assign that `Snodo.Transport.Plug` trusts, and answers 400, 401, and 403 with a `WWW-Authenticate` challenge |
| `Snodo.OAuth.ResourceServer.Native` | A request gate for the native listener, serving the same metadata and applying the same bearer checks before the body is read |
| `Snodo.OAuth.ResourceServer.Verifier` | The token verification behaviour |
| `Snodo.OAuth.ResourceServer.Verifier.JWT` | Verifies JWT access tokens (RFC 9068) with `jose` |
| `Snodo.OAuth.ResourceServer.JWKS` | A supervised key cache: static keys, a JWKS URL, or both |
| `Snodo.OAuth.ResourceServer.ScopePolicy` | A `Snodo.Authorization` policy comparing granted scopes with the scopes each component requires |

The order in a pipeline is metadata, bearer, transport. The metadata plug
answers its own path and passes everything else on; the bearer plug halts
any other request that lacks a valid token; the transport reads identity
from the assign only.

The native listener instead calls a request gate. The gate serves the metadata
path and returns verified identity for MCP requests. The core listener remains
free of Hex dependencies and rejects a gate failure with HTTP 500.

`resource` is the canonical URI of the MCP server, the value clients send as
the RFC 8707 `resource` parameter and authorization servers put in the
token's `aud` claim: `https://mcp.example.com/mcp`, with a lowercase scheme
and host and no trailing slash unless it is part of the path.

## Bandit

Start a key cache and an executor in the supervision tree, and compose the
three plugs in a small endpoint module:

```elixir
defmodule MyApp.MCPEndpoint do
  @behaviour Plug

  alias Snodo.OAuth.ResourceServer.Bearer
  alias Snodo.OAuth.ResourceServer.Metadata
  alias Snodo.OAuth.ResourceServer.Verifier.JWT

  @resource "https://mcp.example.com/mcp"
  @issuer "https://auth.example.com"

  @impl true
  def init(opts) do
    %{
      metadata:
        Metadata.init(
          resource: @resource,
          authorization_servers: [@issuer],
          scopes_supported: ["mcp:read", "mcp:write"]
        ),
      bearer:
        Bearer.init(
          resource: @resource,
          verifier: {JWT, keys: MyApp.JWKS, issuer: @issuer},
          required_scopes: ["mcp:read"]
        ),
      transport: Snodo.Transport.Plug.init(opts)
    }
  end

  @impl true
  def call(conn, plugs) do
    conn
    |> Metadata.call(plugs.metadata)
    |> Bearer.call(plugs.bearer)
    |> Snodo.Transport.Plug.call(plugs.transport)
  end
end
```

```elixir
children = [
  {Snodo.OAuth.ResourceServer.JWKS,
   name: MyApp.JWKS, url: "https://auth.example.com/.well-known/jwks.json"},
  {Snodo.Server.Executor, name: MyApp.SnodoExecutor, max_concurrency: 32, max_queue: 128},
  {Bandit,
   plug: {MyApp.MCPEndpoint, runtime: MyApp.MCPServer.runtime(), executor: MyApp.SnodoExecutor},
   ip: {127, 0, 0, 1},
   port: 4000,
   thousand_island_options: [transport_options: [send_timeout: 5_000, send_timeout_close: true]]}
]
```

Each plug halts the connection it answers, and each `call/2` passes a halted
connection through, so the chain needs no `Plug.Builder`. The transport
options are the ones `snodo_plug` documents.

The example binds to loopback because requests carry bearer tokens over plain
HTTP. Before binding a public interface, put the listener behind a TLS reverse
proxy or configure Bandit with TLS. [Transports](https://hexdocs.pm/snodo/transports.html)
gives the same advice for the native listener.

## Native listener

Start the same JWKS cache and configure the native listener's request gate:

```elixir
children = [
  {Snodo.OAuth.ResourceServer.JWKS,
   name: MyApp.JWKS, url: "https://auth.example.com/.well-known/jwks.json"},
  {Snodo.Transport.StreamableHTTP.Server,
   runtime: MyApp.MCPServer.runtime(),
   ip: {127, 0, 0, 1},
   port: 4000,
   path: "/mcp",
   request_gate:
     {Snodo.OAuth.ResourceServer.Native,
      metadata: [
        resource: "https://mcp.example.com/mcp",
        authorization_servers: ["https://auth.example.com"],
        scopes_supported: ["mcp:read", "mcp:write"]
      ],
      bearer: [
        resource: "https://mcp.example.com/mcp",
        verifier:
          {Snodo.OAuth.ResourceServer.Verifier.JWT,
           keys: MyApp.JWKS, issuer: "https://auth.example.com"},
        required_scopes: ["mcp:read"]
      ]}}
]
```

The gate serves `/.well-known/oauth-protected-resource/mcp` without a token.
It checks bearer tokens before the listener reads an MCP request body and
places verified identity in the request context used by
`Snodo.Authorization`. It gives the same 400, 401, and 403 challenges as the
bearer plug. The listener's `:path` must match the resource URI path, and the
resource URI cannot contain a query; invalid configurations fail at startup.
For a public HTTPS resource, terminate TLS at a reverse proxy and keep the
native listener on a private bind address, as in this example.

[`examples/33_oauth_resource_server.exs`](https://github.com/joshrotenberg/snodo/blob/main/examples/33_oauth_resource_server.exs)
(`mix example.oauth.resource_server` from this package) runs this setup with a static key:
it mints tokens, calls a tool that reads the verified principal, and shows
the 401 and 403 answers.

## Phoenix

Serve the document as a route outside the MCP pipeline and put the bearer
plug in the pipeline that forwards to the transport:

```elixir
pipeline :mcp do
  plug Snodo.OAuth.ResourceServer.Bearer,
    resource: "https://mcp.example.com/mcp",
    verifier:
      {Snodo.OAuth.ResourceServer.Verifier.JWT,
       keys: MyApp.JWKS, issuer: "https://auth.example.com"},
    required_scopes: ["mcp:read"]
end

scope "/" do
  get "/.well-known/oauth-protected-resource/mcp", Snodo.OAuth.ResourceServer.Metadata,
    resource: "https://mcp.example.com/mcp",
    authorization_servers: ["https://auth.example.com"],
    scopes_supported: ["mcp:read", "mcp:write"]

  pipe_through :mcp

  forward "/mcp", Snodo.Transport.Plug,
    runtime: MyApp.MCPServer.runtime(),
    executor: MyApp.SnodoExecutor,
    path: "/mcp"
end
```

`forward` compiles its options into the router, so this form suits a runtime
made only of data; for a runtime that holds functions, use the wrapper Plug in
the [transports guide](https://hexdocs.pm/snodo/transports.html#phoenix-endpoint).
The route path must equal the path the metadata plug derives from
`resource:` (or its `path:` option), since the plug also compares
`conn.request_path`. Keep `Plug.Parsers` away from `/mcp`, as the
[transports guide](https://hexdocs.pm/snodo/transports.html#phoenix-endpoint)
describes.

## Scopes per component

Endpoint-level scopes (`required_scopes:` on the bearer plug) are checked
before the transport and refused with `403` and
`WWW-Authenticate: Bearer error="insufficient_scope", scope="..."`. Scopes
that differ per tool, prompt, or resource go on the runtime as a
`Snodo.Authorization` policy:

```elixir
defmodule MyApp.MCPServer do
  use Snodo.Server,
    name: "my-server",
    version: "1.0.0",
    authorization:
      {Snodo.OAuth.ResourceServer.ScopePolicy,
       required: %{
         {:tool, "publish_package"} => ["packages:write"],
         {:resource, "release_notes"} => ["packages:read"]
       },
       default: ["mcp:read"]}
end
```

`tools/list`, `prompts/list`, and the resource lists then contain only the
components whose scopes the token holds. A call without them is refused
before argument validation with the policy's own JSON-RPC error inside an
HTTP 200, because the request itself was authenticated:

```json
{"code": -32003, "message": "Insufficient scope for tool publish_package",
 "data": {"error": "insufficient_scope", "scope": "packages:write"}}
```

The data mirrors the parameters of an RFC 6750 `insufficient_scope`
challenge, so a client can start a step-up authorization with that scope.
An HTTP-level 403 for a specific tool would need the transport to know the
tool before it reads the body; `snodo_plug` keeps HTTP admission and
per-component policy separate, as its README explains.

## What the bearer plug checks

| Check | Result |
|---|---|
| No `Authorization` header, or another scheme | 401, `Bearer resource_metadata="..."`, and `scope="..."` when the endpoint requires scopes |
| Malformed token, or more than one `Authorization` header | 400 `invalid_request` |
| The verifier refuses the token | 401 `invalid_token`, with the reason's name in `error_description` |
| `exp` has passed, or `nbf` has not arrived, beyond `:leeway` | 401 `invalid_token` |
| `aud` is missing or names none of `:audience` | 401 `invalid_token` |
| A scope in `:required_scopes` is not granted | 403 `insufficient_scope` with `scope="..."` |

A request that passes carries `conn.assigns.mcp_auth`:

```elixir
%{principal: claims["sub"], client_id: claims["client_id"],
  scopes: ["mcp:read"], claims: claims}
```

`scopes` comes from the `scope` claim (a space-separated string) or an
`scp` list. The raw token is not in the assign: an MCP server must not
forward the token it received to another service. Every parameter value in
a challenge is reduced to the characters RFC 6750 allows in a quoted string,
so a verifier reason or a claim cannot break the header.

## Verification and keys

`Snodo.OAuth.ResourceServer.Verifier.JWT` accepts RSA, ECDSA, and EdDSA
signatures by default, never `alg: none`, and requires `iss` to equal a
configured issuer and `exp` to be present. HMAC algorithms can be listed
explicitly for a static `oct` key.

`Snodo.OAuth.ResourceServer.JWKS` fetches the document lazily, refreshes it
after `:ttl_ms` (one hour), refreshes on a token whose `kid` is unknown,
and never fetches more often than `:min_refresh_ms` (one minute), so an
unknown `kid` cannot turn the cache into a request amplifier. A document is
capped at `:max_keys` (32) signature keys. The default fetch uses `:httpc`
over TLS with peer verification against the operating system trust store;
plain `http` is accepted only for loopback hosts. A `:fetch` function
replaces it, which is how the tests run without a network. Static keys
(`keys:`, as JWK maps, PEM strings, `%JOSE.JWK{}` structs, or `{kid, key}`
tuples) are kept across refreshes and can stand alone without a URL.

Another verifier implements `Snodo.OAuth.ResourceServer.Verifier` with one
function, `verify(token, options)`, returning `{:ok, claims}` with string
keys or `{:error, reason}`. The lifetime, audience, and scope checks stay in
the plug, so they apply to every verifier.

## Authorization server

The embedded server was added after `0.5.0`. Use a release that includes
`Snodo.OAuth.AuthorizationServer`. For a development checkout, point
`snodo_oauth` at `integrations/oauth` and `snodo_plug` at `integrations/plug`
in the same checkout. Both use its local `snodo` core.

Embed `Snodo.OAuth.AuthorizationServer` when your application issues its own
access tokens. Use the public HTTPS issuer URL as `:issuer` and include the
exact MCP URL in `:resources`. In this example, clients discover the issuer
from `/.well-known/oauth-protected-resource/mcp`, then fetch its authorization
server metadata. [RFC 8414](https://www.rfc-editor.org/rfc/rfc8414.html).

Start `{Snodo.OAuth.AuthorizationServer.Store.Memory, name: MyApp.OAuthStore}`
before the Bandit listener in your supervision tree. Pass the runtime and
executor options from the [Bandit setup](#bandit) to `MyApp.OAuthEndpoint`.
The example uses a configured public client. Replace the client ID and redirect
URI with your client's values.

Mount `MyApp.OAuthEndpoint` inside your application's endpoint. Configure and
call `Plug.Session` in the enclosing endpoint before delegating the two browser
routes, `GET /authorize` and `POST /consent`. The consent handlers below fetch
that session.

```elixir
defmodule MyApp.OAuthEndpoint do
  @behaviour Plug

  alias Snodo.OAuth.AuthorizationServer
  alias Snodo.OAuth.AuthorizationServer.Store.Memory
  alias Snodo.OAuth.ResourceServer.Bearer
  alias Snodo.OAuth.ResourceServer.Metadata

  @issuer "https://mcp.example.com"
  @resource @issuer <> "/mcp"

  @impl true
  def init(transport_opts) do
    server =
      AuthorizationServer.new(
        issuer: @issuer,
        resources: [@resource],
        scopes_supported: ["mcp:read"],
        store: {Memory, MyApp.OAuthStore},
        consent: &MyApp.Consent.render/2,
        registration: false,
        clients: [
          %{
            "client_id" => "my-mcp-client",
            "redirect_uris" => ["https://client.example.com/callback"],
            "token_endpoint_auth_method" => "none"
          }
        ]
      )

    %{
      server: server,
      metadata:
        Metadata.init(
          resource: @resource,
          authorization_servers: [@issuer],
          scopes_supported: ["mcp:read"]
        ),
      bearer:
        Bearer.init(
          resource: @resource,
          verifier: {AuthorizationServer.Verifier, server},
          required_scopes: ["mcp:read"]
        ),
      transport: Snodo.Transport.Plug.init(transport_opts)
    }
  end

  @impl true
  def call(%Plug.Conn{method: "POST", request_path: "/consent"} = conn, %{server: server}) do
    MyApp.Consent.submit(conn, server)
  end

  def call(conn, plugs) do
    conn
    |> AuthorizationServer.Plug.call(plugs.server)
    |> Metadata.call(plugs.metadata)
    |> Bearer.call(plugs.bearer)
    |> Snodo.Transport.Plug.call(plugs.transport)
  end
end
```

Mount the authorization server plug before a general body parser and the
bearer gate. It reads OAuth request bodies and halts the requests it handles.
Your application routes the browser's consent submission before the bearer
gate, using the same server and its own session and form handling.

### Consent and store lifetime

Use the application's session on both browser routes. In
`MyApp.Consent.render/2`, fetch the session and run `Plug.CSRFProtection`
before rendering the validated
`Snodo.OAuth.AuthorizationServer.AuthorizationRequest`. Show the client
name or ID, redirect host, and requested scopes using HTML escaping. The
form posts to `/consent` and includes `request.id` as `request_id` and the
value from `Plug.CSRFProtection.get_csrf_token/0` as `_csrf_token`.
[Plug.CSRFProtection](https://hexdocs.pm/plug/Plug.CSRFProtection.html).

In `MyApp.Consent.submit/2`, fetch the session, parse the form, and run
`Plug.CSRFProtection`. Scope the form parser to the consent route. Authenticate
the resource owner, map the form's choice to `:approve` or `:deny`, and derive
`subject` from the authenticated user's stable string ID. Pass the submission's
connection so the authorization server can check the pending request's browser
binding cookie. Each pending request has its own cookie, which expires after
approval, denial, or the request lifetime.

```elixir
alias Snodo.OAuth.AuthorizationServer

case conn.body_params do
  %{"request_id" => request_id}
      when is_binary(request_id) and byte_size(request_id) > 0 and decision in [:approve, :deny] ->
    result =
      case decision do
        :approve -> AuthorizationServer.approve(conn, server, request_id, subject: subject)
        :deny -> AuthorizationServer.deny(conn, server, request_id)
      end

    case result do
      {:ok, redirected} -> redirected
      {:error, :unavailable} -> Plug.Conn.send_resp(conn, 503, "Retry this consent submission.")
      {:error, _reason} -> Plug.Conn.send_resp(conn, 400, "Start a new authorization request.")
    end

  _invalid_submission ->
    Plug.Conn.send_resp(conn, 400, "A valid authorization request ID and decision are required.")
end
```

To grant fewer scopes, pass the approved subset as `:scopes`. Denial sends
`access_denied` through the registered client redirect. For clients that
register dynamically, set `:registration` to `true` or supply a function
that evaluates the validated client metadata. Each store admits up to
`:max_registered_clients` dynamic registrations (default 1,000). At
capacity the endpoint returns HTTP 503 with `temporarily_unavailable`
and the issuer continues to authorize existing clients. Increase the limit
or remove obsolete registrations from the backing store to make room. See
`Snodo.OAuth.AuthorizationServer` for supported grants, options, and defaults.

The memory store is local to one process and loses registrations and issued
tokens on restart. Use an adapter implementing
`Snodo.OAuth.AuthorizationServer.Store` when state must survive a restart or
be shared across nodes. With dynamic registration enabled,
`AuthorizationServer.new/1` requires the adapter to export
`register_client/3`. The callback checks the shared capacity and inserts
the client in a single operation. Implement `approve_request/5` as a
transaction that consumes the pending request and stores its authorization
code. Implement `exchange_grant/5` as a transaction that marks the source grant used and
inserts its replacements. Run
`Snodo.OAuth.AuthorizationServer.Store.ContractTest` against the adapter to
check concurrent registration and exchange, rollback, and revocation.

Run `mix example.oauth.authorization_server` from this package to check the
embedded issuer. To try the consent prompt, run the example script with
`mix run ../../examples/37_oauth_authorization_server.exs` from this package.
The example uses a demo user and a preconfigured client. It starts the issuer
and MCP resource on loopback after you approve at the terminal, then calls a
protected tool. Check mode supplies the demo approval automatically.

## Client

`Snodo.OAuth.Client` is a `Snodo.Client.TokenProvider`. Start one per MCP
server and pass it to `Snodo.Client.connect/2`:

```elixir
{:ok, oauth} =
  Snodo.OAuth.Client.start_link(
    resource: "https://mcp.example.com/mcp",
    authorize: fn url ->
      {_output, 0} = System.cmd("open", [url])
      :ok
    end
  )

{:ok, client} =
  Snodo.Client.connect({:http, "https://mcp.example.com/mcp"},
    token_provider: {Snodo.OAuth.Client, oauth}
  )

{:ok, tools} = Snodo.Client.list_tools(client)
```

The first request goes out without a token. The server's `401` carries a
`WWW-Authenticate` challenge, the transport hands it to the client process,
and the flow runs:

1. The protected resource metadata (RFC 9728) from the challenge's
   `resource_metadata` URL or the well-known locations, checked to be for
   this server. A document for another resource stops the flow.
2. The authorization server metadata (RFC 8414, then OpenID Connect
   Discovery, with the well-known segment inserted before an issuer path)
   for the first `authorization_servers` entry. The document's `issuer` must
   equal the issuer used to build the URL, and for the authorization code
   flow its `code_challenge_methods_supported` must list `S256`; otherwise
   the flow stops before registering or authorizing. A fragment in an
   advertised authorization, token, or registration endpoint causes
   discovery to reject the whole document with `{:url_fragment, url}` as
   the error's cause, even if the flow would leave that endpoint unused.
3. A client ID: the `:client_metadata_url` when the server supports client
   ID metadata documents, else the configured `:client_id`, else the
   registration stored for this issuer, else dynamic client registration
   (RFC 7591) with `application_type`, `redirect_uris`, and
   `grant_types` including `refresh_token`.
4. The scope: the challenge's `scope`, else the resource's
   `scopes_supported`, plus scopes granted before, the configured `:scopes`,
   and `offline_access` when the server lists it (SEP-2207).
5. The authorization request with PKCE `S256`, a random `state`, and the
   `resource` (RFC 8707), handed to the `:authorize` function. The client
   preserves endpoint query entries in their original order, including
   repeats and bare keys. It drops entries whose names the flow sets, then
   appends the flow parameters in sorted order. The redirect lands on a
   loopback listener bound before the URL exists (RFC 8252), or the function
   returns it, or the application delivers it with
   `Snodo.OAuth.Client.callback/2` for a `{:external, uri}` redirect. `state`
   is compared in constant time; `iss` is compared exactly when present and
   required when the server advertises it (RFC 9207).
6. The token request, authenticated as the registration or the server
   requires: `none`, `client_secret_basic`, `client_secret_post`, or
   `private_key_jwt`. Only bearer tokens are accepted.

The transport retries the request with the token. Later requests carry it.
An expired token is refreshed with its refresh token before the request; a
refused one starts the flow again after the `401`, with a new registration
when the resource now names another authorization server (SEP-2352); a
`403` `insufficient_scope` starts a step-up for the union of the granted and
the challenged scopes, and is refused when the challenge names nothing the
token lacks, which bounds a server that answers every request with `403`.
Every caller that needs a token while a flow is under way waits for it.

For machine-to-machine clients, `grant: :client_credentials` with
`client_id:` and `client_secret:` (sent as `client_secret_basic` or
`client_secret_post`, whichever the server lists) or `private_key:` (a PEM
string, JWK map, or `JOSE.JWK`, sent as a `private_key_jwt` assertion signed
with the algorithm the key implies) obtains the token before the first
request.

| Module | Role |
|---|---|
| `Snodo.OAuth.Client` | The token provider: one process per server, which runs each flow in a process of its own and holds the stores |
| `Snodo.OAuth.Client.Discovery` | Protected resource and authorization server metadata with the resource and issuer checks |
| `Snodo.OAuth.Client.PKCE` | `S256` verifiers and challenges (RFC 7636) |
| `Snodo.OAuth.Client.TokenStore`, `Snodo.OAuth.Client.RegistrationStore`, `Snodo.OAuth.Client.PendingAuthorizationStore` | Store behaviours; each has an in-memory default under `.Memory` |

Every URL the flow fetches or sends a request to must be `https`, or
`http` to a loopback host. A fragment is refused with `{:url_fragment, url}`,
including in a challenge's `resource_metadata` URL. The authorization
server issuer must also be fragment-free, or discovery returns
`{:invalid_issuer, issuer}`. A malformed query percent escape is refused
with `{:url_query, url}`. A document or token response larger than `max_body_bytes`
(256 KiB) is refused; `:httpc` reads the body before its size is checked, so
the request timeout (`timeout_ms`, 10 seconds) bounds the transfer. Tokens
are kept in the token store and never logged or placed in an error.
`Snodo.OAuth.Client` documents every option.

Against the official conformance runner's client scenarios, every required
`auth/*` scenario passes with this client as the token provider; see the
[conformance workspace](https://github.com/joshrotenberg/snodo/blob/main/conformance/README.md#client-leg). DPoP,
enterprise-managed authorization, and workload identity federation are not
implemented.

## Verification

```sh
cd integrations/oauth
mix deps.get
mix quality
mix quality.types
```

The tests generate RSA, EC, and Ed25519 keys with `jose` and never reach the
network. They cover the metadata document at the root and under a prefix,
every bearer plug outcome and its challenge, JWT verification including
tampering, algorithm confusion, and key rotation through a refresh, the
cache bounds and rate limit, the default fetch against a loopback Bandit
listener, the scope policy through `Snodo.Client.direct/2`, and a full
request path through `snodo_plug` on Bandit: 401 with the metadata URL,
403 `insufficient_scope`, `tools/list` filtered by scope, and a refused
`tools/call`.

The resource server is also checked against the pinned official TypeScript
client, over the native listener and over `snodo_plug`: the SDK discovers the
metadata from the challenge, completes the authorization code flow with
dynamic registration and PKCE, and the `client_credentials` grant, against a
loopback authorization server whose JWKS the resource server fetches. See
`check:oauth` in the
[official client interop](../../interop/official_client/README.md).

The client is tested through `Snodo.Client` against fake authorization and
resource servers on loopback Bandit listeners shaped like the conformance
runner's: discovery at every metadata location, the resource and issuer
checks, each way of establishing a client ID, each token endpoint
authentication method including a verified `private_key_jwt` assertion,
scope selection, step-up and its bound, refresh, re-registration after an
authorization server change, the `iss` cases, the loopback listener and an
external redirect, `state` mismatch, and concurrent callers sharing one flow.
