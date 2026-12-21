defmodule Snodo.OAuth.AuthorizationServer do
  @moduledoc """
  A minimal OAuth 2.1 authorization server for an MCP server to embed.

  Remote MCP clients such as Claude.ai custom connectors and ChatGPT
  developer mode discover the authorization server from the resource's
  metadata, register, send the user to `/authorize`, and exchange the code
  for tokens. This module and `Snodo.OAuth.AuthorizationServer.Plug` supply
  that protocol for an application that does not run a separate identity
  provider. The application keeps its users and its login or consent page.

  | Module | Role |
  |---|---|
  | `Snodo.OAuth.AuthorizationServer` | `new/1` builds the configuration; `approve/4` and `deny/4` finish an authorization from the application's consent handler |
  | `Snodo.OAuth.AuthorizationServer.Plug` | Serves the metadata, registration, authorization, token, and revocation endpoints |
  | `Snodo.OAuth.AuthorizationServer.Verifier` | A `Snodo.OAuth.ResourceServer.Verifier` for the tokens this server issues |
  | `Snodo.OAuth.AuthorizationServer.Store` | The storage behaviour; `Snodo.OAuth.AuthorizationServer.Store.Memory` implements it in memory |

  ## What it implements

  - Authorization server metadata (RFC 8414) at the issuer's well-known path.
  - Dynamic client registration (RFC 7591), on by default, with a policy
    hook; client ID metadata documents, off by default; and clients the
    application configures.
  - The authorization code grant with PKCE `S256` only (RFC 7636), exact
    redirect URI matching with any port for loopback redirect URIs (RFC
    8252), resource indicators (RFC 8707), and the `iss` response parameter
    (RFC 9207). Clients that rely on a single registered redirect URI may
    omit it from both the authorization and token requests.
  - The refresh token grant, with rotation: each refresh token works once,
    and presenting a used one revokes every token issued from the same
    authorization. A code redeemed twice does the same. The refreshed
    access token can carry fewer scopes. The replacement refresh token
    retains the scopes of the token it replaces.
  - Client authentication `none`, `client_secret_basic`, and
    `client_secret_post`.
  - Token revocation (RFC 7009). Expired tokens receive the same response
    and treatment as unknown tokens.

  Tokens are opaque random strings. The store keeps their SHA-256 digests,
  never the tokens. It does not issue JWTs, and it does not implement the
  client credentials grant, introspection (RFC 7662), DPoP, pushed
  authorization requests, or CORS.

  Code exchange and refresh rotation commit the used grant and its
  replacements together. A failed grant read or a rolled-back exchange
  returns HTTP 503 with `temporarily_unavailable` so the client can retry.

  ## The consent step

  When an authorization request is valid, the plug stores it and calls the
  `:consent` callback with the conn and a
  `Snodo.OAuth.AuthorizationServer.AuthorizationRequest`. The callback
  sends a response: typically a page that shows the client's name, the host
  of its redirect URI, and the scopes, with a form that posts the request ID
  back to a route of the application. That route authenticates the user in
  whatever way the application chooses, then calls `approve/4` with the
  subject the token is for, or `deny/4`. Both return the conn redirected to
  the client.

  The callback may also call `approve/4` directly, for a user the
  application has already authenticated, or redirect to a login page and
  approve later. A request expires after `:request_ttl` seconds.

  The plug issues a separate `HttpOnly`, `SameSite=Lax` browser binding
  cookie for each pending request and expires it on approval or denial.
  `approve/4` refuses a request from another browser. Protect the
  application's consent form with CSRF checks. Show the client name and
  redirect host, and require the user to approve unfamiliar clients.

  If the browser sends the configured maximum number of binding cookies,
  `/authorize` responds with `temporarily_unavailable`. Completing a
  pending request or letting its cookie expire frees a slot.

  ## Configuration

      server =
        Snodo.OAuth.AuthorizationServer.new(
          issuer: "https://mcp.example.com",
          resources: ["https://mcp.example.com/mcp"],
          scopes_supported: ["mcp:read", "mcp:write"],
          store: {Snodo.OAuth.AuthorizationServer.Store.Memory, MyApp.OAuthStore},
          consent: &MyApp.Consent.render/2
        )

  `init/1` of a Plug can run at compile time, so give `:consent`,
  `:registration`, and `:clock` as remote function captures
  (`&Module.function/arity`) or `{module, function}` tuples, and the store
  a registered name rather than a pid.

  | Option | Default | Meaning |
  |---|---|---|
  | `:issuer` | required | The issuer identifier: an `https` URL (or `http` to a loopback host) with no query or fragment |
  | `:resources` | required | Canonical URIs of the protected resources tokens may be for; see `Snodo.OAuth.ResourceServer.resource!/1` |
  | `:store` | required | `{module, arg}`; see `Snodo.OAuth.AuthorizationServer.Store` |
  | `:consent` | required | A function of the conn and the `AuthorizationRequest` that sends a response |
  | `:scopes_supported` | `[]` | Scopes clients may request |
  | `:default_scopes` | `:scopes_supported` | Scopes granted when a request names none |
  | `:registration` | `true` | `true` for open dynamic client registration, `false` to turn it off, or a policy function of the validated `Snodo.OAuth.AuthorizationServer.Client` returning `:ok` or `{:error, description}` |
  | `:max_registered_clients` | 1,000 | Maximum dynamic registrations in the store. At capacity the endpoint returns HTTP 503 with `temporarily_unavailable`. |
  | `:client_metadata_documents` | `false` | `true` or options to accept client ID metadata documents; see below |
  | `:clients` | `[]` | Configured clients: maps of RFC 7591 metadata with string keys, plus `"client_id"` and, for a confidential client, `"client_secret"` |
  | `:refresh_tokens` | `true` | Issue refresh tokens to clients registered for the `refresh_token` grant |
  | `:access_token_ttl` | 3,600 | Access token lifetime in seconds |
  | `:refresh_token_ttl` | 2,592,000 | Refresh token lifetime in seconds (30 days); each rotation starts a new lifetime |
  | `:code_ttl` | 60 | Authorization code lifetime in seconds |
  | `:request_ttl` | 600 | How long a pending authorization request waits for `approve/4` or `deny/4` |
  | `:paths` | under the issuer's path | Request paths: `:metadata`, `:authorize`, `:token`, `:register`, `:revoke` |
  | `:metadata` | `%{}` | Further RFC 8414 fields, string keys; computed fields take precedence |
  | `:cookie` | `[]` | `:name` prefix (`"_snodo_oauth"`), `:secure` (true for an `https` issuer), and `:max_pending` (16) for browser binding cookies |
  | `:max_body_bytes` | 65,536 | The largest token, revocation, or registration request body |
  | `:clock` | system time | A zero-arity function returning Unix seconds, for tests |

  With issuer `https://mcp.example.com`, the paths are
  `/.well-known/oauth-authorization-server`, `/authorize`, `/token`,
  `/register`, and `/revoke`. With issuer `https://example.com/oauth`, they
  are `/.well-known/oauth-authorization-server/oauth` (RFC 8414 section
  3.1) and `/oauth/authorize` and so on.

  When the request names no `resource` and one resource is configured,
  that resource is used. A token's `aud` is its resource, so
  `Snodo.OAuth.ResourceServer.Bearer` checks it as for any other issuer.

  ## Client ID metadata documents

  With `client_metadata_documents: true`, a client may use the `https` URL of
  a JSON document describing it as its client ID, and the metadata
  advertises `client_id_metadata_document_supported`. ChatGPT prefers this
  over registration when it is advertised. The server fetches the document
  when it first sees the client ID and caches it in the store. Options:

  | Option | Default | Meaning |
  |---|---|---|
  | `:timeout_ms` | 5,000 | Deadline for resolving, connecting, and reading the response |
  | `:max_body_bytes` | 5,120 | Maximum document body size checked as bytes arrive |
  | `:cache_ttl` | 3,600 | Seconds to keep a document whose response sets no `max-age` |
  | `:max_cache_ttl` | 86,400 | The longest a document is kept, whatever its `max-age` |
  | `:allow_private_addresses` | `false` | Fetch from loopback, private, and link-local addresses, and over `http` to a loopback host; for tests |

  The document's `client_id` must equal its URL, it must list
  `redirect_uris`, and its `token_endpoint_auth_method` must be `none`.
  The server resolves the host, rejects private and special-purpose
  addresses by default, and connects directly to a checked address.
  HTTPS certificate verification uses the host from the document URL.
  The server does not follow redirects.
  """

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer.AuthorizationRequest
  alias Snodo.OAuth.AuthorizationServer.BrowserBinding
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.Grant
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store
  alias Snodo.OAuth.ResourceServer

  @well_known "/.well-known/oauth-authorization-server"
  @scope_token ~r/\A[\x21\x23-\x5B\x5D-\x7E]+\z/
  @loopback ["localhost", "127.0.0.1", "::1"]
  @max_registered_clients 1_000

  @enforce_keys [:issuer, :resources, :store, :consent, :paths]
  defstruct [
    :issuer,
    :store,
    :consent,
    :registration,
    :client_metadata_documents,
    :clock,
    :paths,
    :metadata_body,
    max_registered_clients: @max_registered_clients,
    resources: [],
    scopes_supported: [],
    default_scopes: [],
    clients: %{},
    refresh_tokens: true,
    access_token_ttl: 3_600,
    refresh_token_ttl: 2_592_000,
    code_ttl: 60,
    request_ttl: 600,
    cookie: %{name: "_snodo_oauth", secure: true},
    max_body_bytes: 65_536
  ]

  @type callback :: (... -> term()) | {module(), atom()}

  @type t :: %__MODULE__{
          issuer: String.t(),
          resources: [String.t()],
          store: Store.t(),
          consent: callback(),
          registration: boolean() | callback(),
          max_registered_clients: pos_integer(),
          client_metadata_documents: map() | nil,
          clock: callback() | nil,
          paths: %{atom() => String.t() | nil},
          metadata_body: String.t(),
          scopes_supported: [String.t()],
          default_scopes: [String.t()],
          clients: %{String.t() => Client.t()},
          refresh_tokens: boolean(),
          access_token_ttl: pos_integer(),
          refresh_token_ttl: pos_integer(),
          code_ttl: pos_integer(),
          request_ttl: pos_integer(),
          cookie: %{
            required(:name) => String.t(),
            required(:secure) => boolean(),
            optional(:max_pending) => pos_integer()
          },
          max_body_bytes: pos_integer()
        }

  @type decision_error :: :unknown_request | :expired | :browser_mismatch | :unavailable

  @options [
    :issuer,
    :resources,
    :store,
    :consent,
    scopes_supported: [],
    default_scopes: nil,
    registration: true,
    max_registered_clients: @max_registered_clients,
    client_metadata_documents: false,
    clients: [],
    refresh_tokens: true,
    access_token_ttl: 3_600,
    refresh_token_ttl: 2_592_000,
    code_ttl: 60,
    request_ttl: 600,
    paths: [],
    metadata: %{},
    cookie: [],
    max_body_bytes: 65_536,
    clock: nil
  ]

  @cimd_defaults %{
    timeout_ms: 5_000,
    max_body_bytes: 5_120,
    cache_ttl: 3_600,
    max_cache_ttl: 86_400,
    allow_private_addresses: false
  }

  @doc """
  Validates `opts` and builds the configuration. Raises `ArgumentError` for
  an invalid option. See the module documentation for the options.
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    opts = Keyword.validate!(opts, @options)
    issuer = issuer!(opts[:issuer])
    scopes = scopes!(opts[:scopes_supported], :scopes_supported)
    default_scopes = scopes!(opts[:default_scopes] || scopes, :default_scopes)
    registration = registration!(opts[:registration])

    unless default_scopes -- scopes == [],
      do: raise(ArgumentError, ":default_scopes must be a subset of :scopes_supported")

    server = %__MODULE__{
      issuer: issuer,
      resources: resources!(opts[:resources]),
      store: store!(opts[:store], registration),
      consent: callback!(opts[:consent], 2, :consent),
      registration: registration,
      max_registered_clients: positive!(opts[:max_registered_clients], :max_registered_clients),
      client_metadata_documents: cimd!(opts[:client_metadata_documents]),
      clock: opts[:clock] && callback!(opts[:clock], 0, :clock),
      paths: paths!(issuer, opts[:paths]),
      scopes_supported: scopes,
      default_scopes: default_scopes,
      clients: clients!(opts[:clients]),
      refresh_tokens: boolean!(opts[:refresh_tokens], :refresh_tokens),
      access_token_ttl: positive!(opts[:access_token_ttl], :access_token_ttl),
      refresh_token_ttl: positive!(opts[:refresh_token_ttl], :refresh_token_ttl),
      code_ttl: positive!(opts[:code_ttl], :code_ttl),
      request_ttl: positive!(opts[:request_ttl], :request_ttl),
      cookie: cookie!(issuer, opts[:cookie]),
      max_body_bytes: positive!(opts[:max_body_bytes], :max_body_bytes)
    }

    %{server | metadata_body: JSON.encode!(metadata(server, extra!(opts[:metadata])))}
  end

  @doc """
  The authorization server metadata document (RFC 8414) for `server`.
  """
  @spec metadata(t()) :: map()
  def metadata(%__MODULE__{metadata_body: body}), do: JSON.decode!(body)

  defp metadata(server, extra) do
    origin = origin(server.issuer)
    url = fn key -> origin <> server.paths[key] end
    auth_methods = ["none" | Client.secret_methods()]

    grant_types =
      if server.refresh_tokens,
        do: ["authorization_code", "refresh_token"],
        else: ["authorization_code"]

    extra
    |> Map.merge(%{
      "issuer" => server.issuer,
      "authorization_endpoint" => url.(:authorize),
      "token_endpoint" => url.(:token),
      "revocation_endpoint" => url.(:revoke),
      "response_types_supported" => ["code"],
      "response_modes_supported" => ["query"],
      "grant_types_supported" => grant_types,
      "token_endpoint_auth_methods_supported" => auth_methods,
      "revocation_endpoint_auth_methods_supported" => auth_methods,
      "code_challenge_methods_supported" => ["S256"],
      "authorization_response_iss_parameter_supported" => true
    })
    |> put_optional(server.scopes_supported != [], "scopes_supported", server.scopes_supported)
    |> put_optional(server.registration != false, "registration_endpoint", url.(:register))
    |> put_optional(
      server.client_metadata_documents != nil,
      "client_id_metadata_document_supported",
      true
    )
  end

  defp put_optional(map, true, key, value), do: Map.put(map, key, value)
  defp put_optional(map, false, key, _value), do: Map.delete(map, key)

  @doc """
  Approves a pending authorization request and redirects to the client with
  an authorization code.

  `request` is the `AuthorizationRequest` the consent callback received, or
  its `:id`. Approval consumes the pending request and stores its code
  in one operation.

  ### Approval options

  | Option | Default | Meaning |
  |---|---|---|
  | `:subject` | required | The resource owner the tokens are for: the `sub` claim |
  | `:claims` | `%{}` | Extra claims for every token issued from this authorization, string keys; returned by `Snodo.OAuth.AuthorizationServer.Verifier` |
  | `:scopes` | the requested scopes | A subset of the requested scopes to grant |

  Returns `{:ok, conn}` with the redirect sent, or `{:error, reason}`
  without sending anything: `:unknown_request` when no such request is
  pending (including one already decided), `:expired`, or
  `:browser_mismatch` when the conn lacks the browser binding cookie set
  when the request started. `:unavailable` means the store could not read
  the request or commit the code. The application can retry the approval of
  the pending request in that case.
  """
  @spec approve(Conn.t(), t(), AuthorizationRequest.t() | String.t(), keyword()) ::
          {:ok, Conn.t()} | {:error, decision_error()}
  def approve(%Conn{} = conn, %__MODULE__{} = server, request, opts) when is_list(opts) do
    opts = Keyword.validate!(opts, [:subject, claims: %{}, scopes: nil])
    subject = subject!(opts[:subject])
    claims = claims!(opts[:claims])
    key = request_key!(request)

    with {:ok, pending} <- get_request(server, key),
         :ok <- check_request_expiry(server, pending),
         {:ok, conn} <- BrowserBinding.confirm(conn, server.cookie, pending) do
      scopes = granted_scopes!(opts[:scopes], pending.scopes)
      now = now(server)
      code = Secret.generate()

      grant = %Grant{
        type: :code,
        family: Secret.generate(16),
        client_id: pending.client_id,
        subject: subject,
        scopes: scopes,
        resource: pending.resource,
        claims: claims,
        issued_at: now,
        expires_at: now + server.code_ttl,
        redirect_uri: pending.redirect_uri,
        redirect_uri_required: Map.has_key?(pending.params, "redirect_uri"),
        code_challenge: pending.code_challenge
      }

      replacement = {Secret.hash(code), grant}

      with :ok <- Store.approve_request(server.store, key, pending, replacement, now) do
        {:ok, redirect(conn, server, pending.redirect_uri, pending.state, [{"code", code}])}
      end
    end
  end

  @doc """
  Refuses a pending authorization request and redirects to the client with
  `error=access_denied`.

  Takes the same `request` as `approve/4`. Returns `:unknown_request`,
  `:expired`, or `:browser_mismatch` when the pending request cannot be
  denied. The `:description` option sets `error_description`.
  """
  @spec deny(Conn.t(), t(), AuthorizationRequest.t() | String.t(), keyword()) ::
          {:ok, Conn.t()} | {:error, decision_error()}
  def deny(%Conn{} = conn, %__MODULE__{} = server, request, opts \\ []) when is_list(opts) do
    opts = Keyword.validate!(opts, description: nil)

    with {:ok, conn, pending} <- take_request(conn, server, request) do
      params =
        [{"error", "access_denied"}] ++
          if(opts[:description], do: [{"error_description", opts[:description]}], else: [])

      {:ok, redirect(conn, server, pending.redirect_uri, pending.state, params)}
    end
  end

  defp get_request(server, key) do
    case Store.get_request(server.store, key) do
      :error -> {:error, :unknown_request}
      result -> result
    end
  end

  defp take_request(conn, server, request) do
    with {:ok, %AuthorizationRequest{} = pending} <-
           Store.take_request(server.store, request_key!(request)),
         :ok <- check_request_expiry(server, pending),
         {:ok, conn} <- BrowserBinding.confirm(conn, server.cookie, pending) do
      {:ok, conn, pending}
    else
      :error -> {:error, :unknown_request}
      {:error, _reason} = error -> error
    end
  end

  defp request_key!(%AuthorizationRequest{id: id}) when is_binary(id), do: Secret.hash(id)
  defp request_key!(id) when is_binary(id), do: Secret.hash(id)

  defp request_key!(other),
    do: raise(ArgumentError, "expected an AuthorizationRequest or its id, got: #{inspect(other)}")

  defp check_request_expiry(server, pending),
    do: if(pending.expires_at > now(server), do: :ok, else: {:error, :expired})

  @doc false
  # Redirects to `redirect_uri` with `params`, `state`, and `iss` added to
  # any query it already has.
  @spec redirect(Conn.t(), t(), String.t(), String.t() | nil, [{String.t(), String.t()}]) ::
          Conn.t()
  def redirect(conn, server, redirect_uri, state, params) do
    uri = URI.parse(redirect_uri)
    existing = if uri.query, do: URI.query_decoder(uri.query) |> Enum.to_list(), else: []
    state = if state, do: [{"state", state}], else: []
    query = URI.encode_query(existing ++ params ++ state ++ [{"iss", server.issuer}], :www_form)
    location = URI.to_string(%URI{uri | query: query})

    conn
    |> Conn.put_resp_header("location", location)
    |> Conn.put_resp_header("cache-control", "no-store")
    |> Conn.send_resp(302, "")
    |> Conn.halt()
  end

  @doc false
  @spec now(t()) :: integer()
  def now(%__MODULE__{clock: nil}), do: System.os_time(:second)
  def now(%__MODULE__{clock: clock}), do: invoke(clock, [])

  @doc false
  @spec invoke(callback(), [term()]) :: term()
  def invoke(fun, args) when is_function(fun), do: apply(fun, args)
  def invoke({module, function}, args), do: apply(module, function, args)

  @doc false
  @spec origin(String.t()) :: String.t()
  def origin(url) do
    uri = URI.parse(url)
    URI.to_string(%URI{uri | path: nil, query: nil, fragment: nil})
  end

  # --- Option validation ---------------------------------------------------

  defp issuer!(issuer) when is_binary(issuer) do
    case URI.new(issuer) do
      {:ok, %URI{scheme: scheme, host: host, query: nil, fragment: nil, userinfo: nil} = uri}
      when host not in [nil, ""] and
             (scheme == "https" or (scheme == "http" and host in @loopback)) ->
        path = if uri.path in [nil, "", "/"], do: nil, else: String.trim_trailing(uri.path, "/")
        URI.to_string(%URI{uri | host: String.downcase(host), path: path})

      _other ->
        raise ArgumentError,
              ":issuer must be an https URL (or http to a loopback host) with no query, " <>
                "fragment, or userinfo, got: #{inspect(issuer)}"
    end
  end

  defp issuer!(other), do: raise(ArgumentError, ":issuer is required, got: #{inspect(other)}")

  defp resources!([_ | _] = resources),
    do: resources |> Enum.map(&ResourceServer.resource!/1) |> Enum.uniq()

  defp resources!(other),
    do:
      raise(ArgumentError, ":resources must be a non-empty list of URIs, got: #{inspect(other)}")

  defp store!({module, _arg} = store, registration) when is_atom(module) do
    unless Code.ensure_loaded?(module),
      do: raise(ArgumentError, ":store module #{inspect(module)} could not be loaded")

    if registration != false and not function_exported?(module, :register_client, 3),
      do:
        raise(ArgumentError, ":store module #{inspect(module)} must implement register_client/3")

    store
  end

  defp store!(other, _registration),
    do: raise(ArgumentError, ":store must be {module, arg}, got: #{inspect(other)}")

  defp callback!(fun, arity, _key) when is_function(fun, arity), do: fun

  defp callback!({module, function} = callback, arity, key)
       when is_atom(module) and is_atom(function) do
    _ = Code.ensure_loaded(module)

    if function_exported?(module, function, arity),
      do: callback,
      else:
        raise(
          ArgumentError,
          "#{inspect(key)}: #{inspect(module)}.#{function}/#{arity} is not exported"
        )
  end

  defp callback!(other, arity, key),
    do:
      raise(
        ArgumentError,
        "#{inspect(key)} must be a function of arity #{arity} or {module, function}, got: #{inspect(other)}"
      )

  defp registration!(value) when is_boolean(value), do: value
  defp registration!(policy), do: callback!(policy, 1, :registration)

  defp cimd!(false), do: nil
  defp cimd!(true), do: @cimd_defaults

  defp cimd!(opts) when is_list(opts) do
    config =
      Map.merge(@cimd_defaults, Map.new(Keyword.validate!(opts, Map.to_list(@cimd_defaults))))

    for key <- [:timeout_ms, :max_body_bytes, :cache_ttl, :max_cache_ttl],
        do: positive!(config[key], key)

    boolean!(config.allow_private_addresses, :allow_private_addresses)
    config
  end

  defp cimd!(other),
    do:
      raise(
        ArgumentError,
        ":client_metadata_documents must be a boolean or a keyword list, got: #{inspect(other)}"
      )

  defp paths!(issuer, paths) when is_list(paths) do
    paths = Keyword.validate!(paths, [:metadata, :authorize, :token, :register, :revoke])
    prefix = URI.parse(issuer).path || ""

    defaults = %{
      metadata: @well_known <> prefix,
      authorize: prefix <> "/authorize",
      token: prefix <> "/token",
      register: prefix <> "/register",
      revoke: prefix <> "/revoke"
    }

    resolved = Map.merge(defaults, Map.new(paths), fn _key, _default, path -> path!(path) end)

    if resolved |> Map.values() |> Enum.uniq() |> length() != map_size(resolved),
      do: raise(ArgumentError, ":paths must all differ, got: #{inspect(resolved)}")

    resolved
  end

  defp paths!(_issuer, other),
    do: raise(ArgumentError, ":paths must be a keyword list, got: #{inspect(other)}")

  defp path!("/" <> _rest = path), do: path
  defp path!(other), do: raise(ArgumentError, "a path must be absolute, got: #{inspect(other)}")

  defp scopes!(scopes, key) when is_list(scopes) do
    if Enum.all?(scopes, &(is_binary(&1) and Regex.match?(@scope_token, &1))),
      do: Enum.uniq(scopes),
      else:
        raise(
          ArgumentError,
          "#{inspect(key)} must be a list of RFC 6749 scope tokens, got: #{inspect(scopes)}"
        )
  end

  defp scopes!(other, key),
    do: raise(ArgumentError, "#{inspect(key)} must be a list, got: #{inspect(other)}")

  defp clients!(clients) when is_list(clients) do
    Map.new(clients, fn client ->
      client = Client.configured!(client)
      {client.client_id, client}
    end)
  end

  defp clients!(other),
    do: raise(ArgumentError, ":clients must be a list of maps, got: #{inspect(other)}")

  defp cookie!(issuer, opts) when is_list(opts) do
    opts =
      Keyword.validate!(opts,
        name: "_snodo_oauth",
        secure: String.starts_with?(issuer, "https:"),
        max_pending: BrowserBinding.default_max_pending()
      )

    unless is_binary(opts[:name]) and Regex.match?(~r/\A[A-Za-z0-9_\-]+\z/, opts[:name]),
      do:
        raise(ArgumentError, ":cookie name must be a cookie token, got: #{inspect(opts[:name])}")

    %{
      name: opts[:name],
      secure: boolean!(opts[:secure], :secure),
      max_pending: positive!(opts[:max_pending], :max_pending)
    }
  end

  defp cookie!(_issuer, other),
    do: raise(ArgumentError, ":cookie must be a keyword list, got: #{inspect(other)}")

  defp extra!(%{} = extra) do
    if Enum.all?(Map.keys(extra), &is_binary/1),
      do: extra,
      else: raise(ArgumentError, ":metadata must have string keys, got: #{inspect(extra)}")
  end

  defp extra!(other), do: raise(ArgumentError, ":metadata must be a map, got: #{inspect(other)}")

  defp positive!(value, _key) when is_integer(value) and value > 0, do: value

  defp positive!(value, key),
    do: raise(ArgumentError, "#{inspect(key)} must be a positive integer, got: #{inspect(value)}")

  defp boolean!(value, _key) when is_boolean(value), do: value

  defp boolean!(value, key),
    do: raise(ArgumentError, "#{inspect(key)} must be a boolean, got: #{inspect(value)}")

  defp subject!(subject) when is_binary(subject) and subject != "", do: subject

  defp subject!(other),
    do: raise(ArgumentError, ":subject must be a non-empty string, got: #{inspect(other)}")

  defp claims!(%{} = claims) do
    if Enum.all?(Map.keys(claims), &is_binary/1),
      do: claims,
      else: raise(ArgumentError, ":claims must have string keys, got: #{inspect(claims)}")
  end

  defp claims!(other), do: raise(ArgumentError, ":claims must be a map, got: #{inspect(other)}")

  defp granted_scopes!(nil, requested), do: requested

  defp granted_scopes!(scopes, requested) when is_list(scopes) do
    if scopes -- requested == [],
      do: Enum.uniq(scopes),
      else:
        raise(
          ArgumentError,
          ":scopes must be a subset of the requested scopes #{inspect(requested)}, got: #{inspect(scopes)}"
        )
  end

  defp granted_scopes!(other, _requested),
    do: raise(ArgumentError, ":scopes must be a list, got: #{inspect(other)}")
end
