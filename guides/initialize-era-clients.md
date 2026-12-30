# Initialize-era clients

The runtime remains 2026-only by default. Applications can opt into
`Snodo.Protocol.V2025_11_25` and `Snodo.Protocol.V2025_06_18` alongside
`Snodo.Protocol.V2026_07_28`, in that preference order after the latest dialect.
Merely loading a module does not enable it.

## HTTP

`initialize` selects the exact requested enabled legacy version, or the first
configured initialize-capable dialect for an unsupported proposal. Malformed
initialization and conflicting version headers fail. Clients should send
`MCP-Protocol-Version` on subsequent requests. When a request omits the version
and carries no modern protocol markers, Snodo can use the session's negotiated
version. In sessionless mode it uses a configured March 2025 dialect if one is
enabled, or the first configured legacy dialect. Initialization does not
require the version header.
`notifications/initialized` returns an empty HTTP 202 response. Ping is supported.
JSON-RPC errors from executing a request, such as an
unknown tool or method, are returned with HTTP 200, because clients of these
revisions treat a non-2xx answer as a transport failure and 404 as an expired
session. Admission failures (media type, Origin, or an unsupported
`MCP-Protocol-Version`) keep their 4xx statuses. Authentication remains
application owned and is evaluated for each request; session or client metadata
never becomes an identity.

By default the dialects run sessionless: GET and DELETE return 405, and there
is no HTTP session ID, session process, or retained client capability state.
Applications must supply the existing cancellation scope for peers that need
separate request-id namespaces. With the transport's `sessions:` option,
`initialize` starts a `Snodo.Session` and returns `Mcp-Session-Id`, and later
requests must carry it; see [Sessions](#sessions).

## Stdio

Over stdio the version is negotiated once per connection. `initialize` selects
a version as it does over HTTP, and `Snodo.Transport.Stdio` records the version
from the successful result. Every later message on the connection is handled
as if it carried `MCP-Protocol-Version` with that version, so dialect
selection, validation, and result shaping are the same as over HTTP.
`notifications/initialized` gets no reply, and a repeated `initialize`
negotiates again. A request sent before `initialize` carries no version and is
not handled by a legacy dialect. A 2026-07-28 client never sends `initialize`,
so its messages are unaffected. Progress and `notifications/cancelled` work as
they do for 2026-07-28 clients on the same transport. With `sessions: true` the
connection is the client's session, with no ID.

## Shared behavior

The shared router handles tools, prompts, resource lists/templates/reads,
completion and pagination. Legacy wire shaping omits 2026 resultType, cache and
server metadata fields. Legacy structured output and output schemas require an
object. A tool whose input or output schema is not an object is left out of
`tools/list` on these dialects, and a call to it returns -32602 before it runs;
`Snodo.Server.Runtime.new/1` logs a warning naming such tools when a legacy
dialect is enabled. The 2026-07-28 dialect still lists and calls them.
Execution errors retain readable content with isError; protocol errors
remain JSON-RPC errors. Request-bound progress can use SSE; cancellation retains
the executor's authenticated isolation. The server supplies `inputResponses`
and `requestState` on a session. For Tasks on 2025-11-25, install
`Snodo.Extensions.Tasks.Legacy` from the Tasks package and enable sessions.
The adapter serves `tasks/get` and `tasks/result`. Set `cancel: true` with
its runner to enable `tasks/cancel`. Add a list of `:task_tools` to the same
configuration to enable optional task-augmented calls.
With the Memory, DETS, SQLite, or PostgreSQL store, set `list: true` to enable
scoped, paginated `tasks/list`. Apply the separate
[SQLite V3 migration](https://github.com/joshrotenberg/snodo/blob/main/extensions/tasks_sqlite/README.md#migration)
or [PostgreSQL V3 migration](https://github.com/joshrotenberg/snodo/blob/main/extensions/tasks_postgres/README.md#migration)
before enabling listing on that store.

To deliver optional `notifications/tasks/status` on the session stream, set
`status_notifications: true` on the legacy Tasks adapter and configure a
runtime subscription source. A `Snodo.Subscription.Hub` receives committed
status changes from the task's initial local run. Applications can publish
events using `Snodo.Extensions.Tasks.Legacy.status_event/2` with an authorized request
context from the receiving session.

Configured capabilities must be implemented by at least one enabled profile.
`listChanged` and `subscribe` (with a configured `subscription_source`) are
advertised by `server/discover` for 2026-07-28, and in the `initialize` result
only to a client that gets a session; a sessionless client never receives
those notifications. Installing the modern Tasks extension requires the
2026-07-28 dialect. The separate legacy adapter targets 2025-11-25.

## Sessions

Sessions are a separate opt-in from the dialects, so enabling 2025-11-25 or
2025-06-18 changes nothing until a transport is also given `sessions:`. The
options, limits, status codes, and the sticky load balancing a multi-node
deployment needs are in the
[transports guide](transports.md#initialize-era-sessions).

On a session:

- A handler's input requests reach the client as server-initiated requests. A
  handler written for 2026-07-28 returns `Snodo.Result.input_required/1` with
  `Snodo.Elicitation`, `Snodo.Sampling`, or `Snodo.Roots` requests; the
  transport sends each one as `elicitation/create`, `sampling/createMessage`,
  or `roots/list` on the request's response stream, and calls the handler
  again with the answers in `Snodo.Context.input_responses`. One handler
  serves both eras. Without a session the result fails with -32603, as before.
- `resources/subscribe` and `resources/unsubscribe` change the resources the
  session watches, and `notifications/resources/updated`,
  `notifications/tools/list_changed`, `notifications/prompts/list_changed`,
  and `notifications/resources/list_changed` carry the runtime's
  `:subscription_source` events. One `Snodo.Subscription.Hub` can feed
  2026-07-28 `subscriptions/listen` streams and initialize-era sessions.
  Without a session these methods answer -32601.
- `logging/setLevel` holds for the rest of the session.
- `notifications/cancelled` cancels a request in flight on the same session,
  over HTTP as well as stdio.
- `Snodo.Context.session` is the session's `Snodo.Session` snapshot, and
  `Snodo.Context.client_capabilities` and `client_info` are the ones the client
  sent with `initialize`.

`Last-Event-ID` resumability is not implemented.

## Official conformance

The official runner's frozen 2025-11-25 requirement set runs in CI against a
fixture with these dialects enabled. With sessions on, all 30 required
scenarios pass, on the native listener and on the Plug. A separate sessionless
lane keeps the default mode gated: 23 of 30 pass there, and the failures are
the server-initiated sampling and elicitation and `resources/subscribe`
scenarios, which need a session, plus a warning that no session ID is issued.
The 2025-06-18 run has no frozen set; with sessions on, all 27 of its scenarios
pass. `logging/setLevel` is implemented; see the [logging guide](logging.md).
See the
[conformance lanes](https://github.com/joshrotenberg/snodo/blob/main/conformance/README.md#additional-server-lanes).

## Snodo.Client as an initialize-era client

`Snodo.Client` speaks these two versions as well as 2026-07-28, so it can call
a server built on an older SDK, or a snodo server configured with only these
dialects. By default `connect/2` probes with `server/discover` and falls back
to `initialize` with 2025-11-25, then 2025-06-18; `protocol:` pins a version.
The negotiated session, the `Mcp-Session-Id` handling, `DELETE` on close, and
the routing of the server's own requests (`elicitation/create`,
`sampling/createMessage`, `roots/list`) to the client's input handlers are
described in the [client guide](client.md#protocol-versions).
Against a snodo server with these dialects, a direct, stdio, or HTTP client
negotiates without any application code: the runtime's registry (direct) or
the probe (stdio and HTTP) picks the version.

## Official Go SDK

On 2026-12-30, Go SDK v1.9.1 and Snodo revision `4fa94c8` listed and
called a tool in both directions over stdio and loopback Streamable HTTP.
Both clients used their default negotiation settings. The tools returned
the requested Unicode text. [Go SDK v1.9.1][go-sdk-release]

| Protocols available on the server | Selection in both directions |
| --- | --- |
| All three Snodo dialects | `server/discover` selected 2026-07-28 |
| 2026-07-28 only | `server/discover` selected 2026-07-28 |
| 2025-11-25 only | After discovery was rejected, `initialize` selected 2025-11-25 |
| 2025-06-18 only | After discovery was rejected, `initialize` selected 2025-06-18 |

The HTTP fixtures enabled initialize-era sessions on Snodo and used
`StreamableHTTPOptions.Stateless = true` on the Go server. With a stateful Go
HTTP server and its default protocol list, Snodo fell back to 2025-11-25 and
called the echo tool. The Go SDK serves 2026-07-28 over HTTP in stateless mode.
[Go SDK HTTP transport][go-sdk-http]

## Official Rust SDK

On 2026-12-30, Rust SDK `rmcp` 3.16.0 and Snodo revision `fc4a2b4`
listed and called a tool in both directions over stdio and loopback
Streamable HTTP. Successful calls preserved the Unicode input. The Snodo
fixtures enabled initialize-era sessions on both transports.
[Rust SDK 3.16.0][rust-sdk-release]

The Rust client's default `ServiceExt::serve` starts with `initialize`.
This Auto configuration tries `server/discover` first.
[Rust client lifecycle][rust-sdk-lifecycle]

```rust
ClientLifecycleMode::Auto {
    preferred_versions: vec![
        ProtocolVersion::V_2026_07_28,
        ProtocolVersion::V_2025_11_25,
        ProtocolVersion::V_2025_06_18,
    ],
    legacy_version: Some(ProtocolVersion::V_2025_11_25),
}
```

| Protocols enabled on Snodo | Default on both transports | Auto on both transports |
| --- | --- | --- |
| All three Snodo dialects | 2025-11-25 | 2026-07-28 |
| 2026-07-28 only | `initialize` rejected with `-32600` | 2026-07-28 |
| 2025-11-25 only | 2025-11-25 | 2025-11-25 |
| 2025-06-18 only | 2025-06-18 | 2025-06-18 |

For Auto against legacy-only Snodo HTTP servers, include the legacy versions
in `preferred_versions` after 2026-07-28. When the discovery probe's
`MCP-Protocol-Version` header names a disabled version, Snodo returns
HTTP 400 with `-32022` and lists the enabled versions in
`error.data.supported`. If a listed version is preferred, `rmcp` retries
discovery with it, receives `-32600`, and falls back to `initialize`.
With only 2026-07-28 preferred, `rmcp` reports no compatible version on
this `-32022` response even if `legacy_version` is set. Against the same
legacy-only fixtures on stdio, the first probe receives `-32600` and
`rmcp` falls back immediately.
[Rust discovery retry path][rust-sdk-discovery]

In the reverse direction, `Snodo.Client` selected 2026-07-28 on mixed and
modern-only `rmcp` servers and initialized on both legacy-only fixtures.
The HTTP checks ran with the Rust server's legacy session mode enabled
and disabled.

## Official Java SDK

On 2026-12-30, Java SDK 2.2.1 and Snodo revision `7d6119f` listed and
called a tool in both directions over stdio and loopback Streamable HTTP.
Successful calls preserved the Unicode input. The Snodo fixtures enabled
initialize-era sessions. [Java SDK 2.2.1][java-sdk-release]

Java provides a modern client for 2026-07-28 and a legacy client for the
initialize-era revisions. In the probe, the modern client sent `tools/list`
first. The legacy client started with `initialize`.
[Java client APIs][java-sdk-client]

| Protocols enabled on Snodo | Modern client on both transports | Legacy client over stdio | Legacy client over HTTP with defaults |
| --- | --- | --- | --- |
| All three Snodo dialects | 2026-07-28 | 2025-11-25 | 2025-11-25 |
| 2026-07-28 only | 2026-07-28 | Rejected | Rejected |
| 2025-11-25 only | Rejected | 2025-11-25 | 2025-11-25 |
| 2025-06-18 only | Rejected | 2025-06-18 | Rejected with HTTP 400 and `-32022` |

For a Snodo HTTP server offering only 2025-06-18, set the Java legacy
transport's supported version list to that revision. The default transport
sends 2025-11-25 in both the `MCP-Protocol-Version` header and the
`initialize` body. Snodo rejects that header before dispatch. The following
setting sends 2025-06-18 in both places.
[Java legacy HTTP transport builder][java-sdk-http]

```java
var transport = HttpClientStreamableHttpTransport.builder("http://127.0.0.1:8080")
    .endpoint("/mcp")
    .supportedProtocolVersions(List.of("2025-06-18"))
    .build();
```

In the reverse direction, `Snodo.Client` negotiated 2026-07-28 with the
Java modern server and 2025-11-25 with the Java legacy server on both
transports. The HTTP fixtures used the SDK's servlet transports.

## Official Swift SDK

On 2026-12-30, Swift SDK 1.0.0 and Snodo revision `bad31a0` listed and
called a tool over stdio and loopback Streamable HTTP in both directions.
Successful calls preserved the Unicode input. The Snodo fixtures enabled
initialize-era sessions. [Swift SDK 1.0.0][swift-sdk-release]

The Swift client's default `.automatic` mode attempts `server/discover`
before falling back to `initialize`. The probe also exercised `.handshake`
to start with `initialize` and `.stateless(version:)` to require discovery.
[Swift client negotiation][swift-sdk-client]

| Protocols enabled on Snodo | Automatic over stdio | Automatic over HTTP |
| --- | --- | --- |
| All three Snodo dialects | 2026-07-28 | 2026-07-28 |
| 2026-07-28 only | 2026-07-28 | 2026-07-28 |
| 2025-11-25 only | 2025-11-25 after discovery was rejected | 2025-11-25 after discovery was rejected |
| 2025-06-18 only | 2025-06-18 after discovery was rejected | Fallback `initialize` rejected with HTTP 400 and `-32022` |

On a Snodo HTTP server offering only 2025-06-18, the Swift transport's
default fallback sends a 2025-11-25 `MCP-Protocol-Version` header. Snodo
rejects that header before dispatch. Set `.handshake` on the client and
2025-06-18 as the transport's initial version. This sends the June header
with a November proposal in the `initialize` body. Snodo then negotiates
2025-06-18. [Swift HTTP version header][swift-sdk-http]

```swift
let client = Client(
    name: "snodo-client", version: "1.0.0",
    configuration: .init(protocolMode: .handshake)
)
let transport = HTTPClientTransport(endpoint: endpoint, protocolVersion: "2025-06-18")
try await client.connect(transport: transport)
```

In the reverse direction, `Snodo.Client` used 2026-07-28 by default
against the Swift SDK's conformance fixture on both transports. Pinning
either initialize-era dialect also succeeded on both transports.

## Official C# SDK

On 2026-12-30, C# SDK 2.5.0 on .NET 10 listed and called a tool on
Snodo revision `951ca61` over stdio. Loopback Streamable HTTP passed with
the request buffering shown below. The fixtures enabled initialize-era
sessions, and successful calls preserved the Unicode input.
[C# SDK 2.5.0][csharp-sdk-release]

On .NET 10, the SDK's unbuffered HTTP/1.1 client sent chunked POST bodies.
The native Snodo listener and `Snodo.Transport.Plug` on Bandit returned
HTTP 411 before dispatch. Supply an `HttpClient` with a handler that
buffers each POST body so .NET can send its `Content-Length`. Match the
buffer limit to the server's `:max_body_bytes` (2,000,000 by default).
[C# SDK HTTP request body][csharp-sdk-http]

```csharp
using ModelContextProtocol.Client;

using var http = new HttpClient(new BufferMcpPosts(new SocketsHttpHandler()));
var transport = new HttpClientTransport(new HttpClientTransportOptions
{
    Endpoint = new Uri("http://127.0.0.1:8080/mcp"),
    TransportMode = HttpTransportMode.StreamableHttp,
}, http);
await using var client = await McpClient.CreateAsync(transport);

sealed class BufferMcpPosts(HttpMessageHandler innerHandler) : DelegatingHandler(innerHandler)
{
    protected override async Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request, CancellationToken cancellationToken)
    {
        if (request.Method == HttpMethod.Post && request.Content is { } content)
            await content.LoadIntoBufferAsync(2_000_000, cancellationToken);

        return await base.SendAsync(request, cancellationToken);
    }
}
```

With `McpClientOptions.ProtocolVersion` unset, the SDK first sends
`server/discover`. On both stdio and buffered HTTP it selected 2026-07-28
against mixed and modern-only fixtures and fell back to `initialize`
against each legacy-only fixture. The HTTP fallback sent `initialize`
without the `MCP-Protocol-Version` request header. An explicit legacy
version starts with `initialize` and requires the server to negotiate
that version. [C# SDK client options][csharp-sdk-client]

In the reverse direction, `Snodo.Client` connected to C# SDK servers over
both transports. It selected 2026-07-28 against default and modern-only
servers and initialized successfully against either legacy-only server.

## Official Kotlin SDK

On 2026-12-30, Kotlin SDK 0.17.1 on JVM 21 and Snodo revision `9a7a1e9`
listed and called a tool over stdio and loopback Streamable HTTP with Ktor
CIO 3.6.1. The Snodo fixtures enabled initialize-era sessions. Successful
calls preserved the Unicode input. [Kotlin SDK 0.17.1][kotlin-sdk-release]

The default Kotlin client starts with `initialize` and proposes 2025-11-25.
Set the experimental `VersionNegotiationMode.Auto` to start with
`server/discover` and allow fallback to `initialize`.
[Kotlin client negotiation modes][kotlin-sdk-client]

```kotlin
import io.modelcontextprotocol.kotlin.sdk.ExperimentalMcpApi
import io.modelcontextprotocol.kotlin.sdk.client.Client
import io.modelcontextprotocol.kotlin.sdk.client.ClientOptions
import io.modelcontextprotocol.kotlin.sdk.client.VersionNegotiationMode
import io.modelcontextprotocol.kotlin.sdk.types.Implementation

@OptIn(ExperimentalMcpApi::class)
fun snodoClient() = Client(
    Implementation(name = "snodo-client", version = "1.0.0"),
    ClientOptions(versionNegotiation = VersionNegotiationMode.Auto),
)
```

| Protocols enabled on Snodo | Default client on both transports | Auto on both transports |
| --- | --- | --- |
| All three Snodo dialects | 2025-11-25 | 2026-07-28 |
| 2026-07-28 only | Rejected | 2026-07-28 |
| 2025-11-25 only | 2025-11-25 | 2025-11-25 |
| 2025-06-18 only | 2025-06-18 | 2025-06-18 |

On legacy-only HTTP fixtures, the discovery probe received HTTP 400 with
`-32022`. The fallback sent `initialize` without a
`MCP-Protocol-Version` header and proposed 2025-11-25 in the body. The
June-only fixture selected 2025-06-18. `VersionNegotiationMode.Pin("2026-07-28")`
required the modern dialect on both transports.

In the reverse direction, `Snodo.Client` used 2026-07-28 over stdio and
against Kotlin's `mcpStatelessStreamableHttp` route. The stateful
`mcpStreamableHttp` route returned HTTP 400 with `-32000` ("Server not
initialized") during discovery, so the default Snodo client fell back to
2025-11-25. Pinning 2026-07-28 skips discovery, and the stateful route then
rejected `tools/list` with the same error. Use the stateless route for
2026-07-28 over HTTP. Both legacy pins passed over stdio and on both routes.
[Kotlin stateful route][kotlin-sdk-stateful] and
[stateless request routing][kotlin-sdk-stateless]

## Official Ruby SDK

On 2026-12-30, Ruby SDK 1.15.0 on Ruby 4.1.0 and Snodo revision `74a70ed`
listed and called a tool over stdio and loopback Streamable HTTP. The
Snodo fixtures enabled initialize-era sessions. Successful calls
preserved the Unicode input. [Ruby SDK 1.15.0][ruby-sdk-release]

With either bundled transport, `MCP::Client#connect` defaults to automatic
negotiation. It tries `server/discover` first and falls back to `initialize`
on the legacy-only fixtures. `mode: :legacy` starts with `initialize`.
`mode: :modern` requires the modern lifecycle.
[Ruby client connection options][ruby-sdk-client]

| Protocols enabled on Snodo | Default on both transports | Legacy mode | Modern mode |
| --- | --- | --- | --- |
| All three Snodo dialects | 2026-07-28 | 2025-11-25 | 2026-07-28 |
| 2026-07-28 only | 2026-07-28 | Rejected | 2026-07-28 |
| 2025-11-25 only | 2025-11-25 | 2025-11-25 | Rejected |
| 2025-06-18 only | 2025-06-18 | 2025-06-18 | Rejected |

On legacy-only HTTP fixtures, the discovery probe received HTTP 400 with
`-32022`. The fallback sent `initialize` without a
`MCP-Protocol-Version` header and proposed 2025-11-25 in the body. The
June-only fixture selected 2025-06-18. An explicit 2026-07-28 request
propagated the discovery rejection on both transports.

With `mode` unset, an explicit legacy version skips discovery and becomes
the `initialize` proposal. The client can accept another supported legacy
version in the response. This June proposal negotiated 2025-06-18 on a
mixed fixture and 2025-11-25 on a November-only fixture. Read
`client.protocol_version` for the negotiated value.
[Ruby legacy version selection][ruby-sdk-legacy]

```ruby
client.connect(protocol_version: "2025-06-18")
```

In the reverse direction, `Snodo.Client` selected 2026-07-28 over stdio
and on Puma with both Ruby HTTP transport settings. Modern HTTP requests
carried no session ID even when the transport could create initialize-era
sessions. Both legacy pins passed on stdio and both HTTP settings. With
Ruby's default `stateless: false`, the Snodo client reused the session ID
from `initialize` on subsequent legacy requests. With `stateless: true`,
legacy `initialize` succeeded without issuing a session ID.
[Ruby HTTP routing][ruby-sdk-http] and [legacy session handling][ruby-sdk-session]

## Official PHP SDK

On 2026-12-30, PHP SDK 0.10.0 on PHP 8.4.29 and Snodo revision `bc43435`
listed and called a tool over stdio and loopback Streamable HTTP. The
HTTP client used Symfony HttpClient 7.4.28, and the Snodo fixtures enabled
initialize-era sessions. Successful calls preserved the Unicode input.
[PHP SDK 0.10.0][php-sdk-release]

The PHP client defaults to a 2026-07-28 discovery probe and a 2025-11-25
handshake fallback. Setting `setProtocolVersion(ProtocolVersion::V2026_07_28)`
keeps that fallback. With a modern preference, set
`setFallbackProtocolVersion(null)` to require the modern lifecycle.
A legacy preference starts with `initialize`.
[PHP client builder][php-sdk-client]

```php
use Mcp\Client\Client;

$client = Client::builder()
    ->setFallbackProtocolVersion(null)
    ->build();
```

| Protocols enabled on Snodo | Default on both transports | November preference | Fallback disabled |
| --- | --- | --- | --- |
| All three Snodo dialects | 2026-07-28 | 2025-11-25 | 2026-07-28 |
| 2026-07-28 only | 2026-07-28 | Rejected | 2026-07-28 |
| 2025-11-25 only | 2025-11-25 | 2025-11-25 | Rejected |
| 2025-06-18 only | 2025-06-18 | 2025-06-18 | Rejected |

On legacy-only HTTP fixtures, discovery received HTTP 400 with `-32022`.
The fallback sent `initialize` without an `MCP-Protocol-Version` header
and proposed 2025-11-25. Setting
`setFallbackProtocolVersion(ProtocolVersion::V2025_06_18)` changed the
proposal to June. The client accepted a November counteroffer on the
November-only fixture. [PHP discovery and fallback][php-sdk-fallback]

In the reverse direction, `Snodo.Client` selected 2026-07-28 over stdio
and on ReactPHP HTTP with the SDK's `StreamableHttpTransport`. Both
legacy pins also passed on stdio and on HTTP with sessions on or off.
Modern HTTP requests carried no session ID in either setting. Legacy
HTTP requests reused the session ID returned by `initialize` when
sessions were enabled through `setSession`.
[PHP HTTP routing][php-sdk-http] and [PHP session options][php-sdk-session]

## Native client evidence

HTTP loopback checks on 2026-09-21 against a real application server:

- Claude Code 2.1.273 `mcp list` initializes with 2025-11-25, connects, and
  lists tools.
- Codex 0.149.0 initializes with 2025-06-18, lists tools, resources, and
  resource templates, calls a tool, and reads both a fixed resource and a
  templated one.
- A restricted Claude print session uses 2026-07-28 `server/discover` and calls
  the same tool.

Stdio checks on 2026-09-26 against a probe server with these dialects enabled:

- Codex 0.157.1 initializes with 2025-06-18, sends `notifications/initialized`,
  lists tools, and calls a tool.
- Claude Code 2.1.283 sends a 2026-07-28 `server/discover` probe, lists tools,
  and calls the same tool. It does not use these dialects.

These checks show that the implemented workflows work with those clients. They
are not general SDK conformance. The test suite covers literal legacy requests,
shared routing, pagination, rejection cases, mixed-version routing, HTTP
progress, cross-principal cancellation, and stdio negotiation.

### MCP Inspector CLI

On 2026-12-26, MCP Inspector CLI 2.21.0 (TypeScript SDK 2.6.0) ran on Node.js
26.15.1 on macOS arm64. The checks used stdio and loopback Streamable HTTP
with sessions enabled for the initialize-era dialects.
[Inspector CLI documentation][inspector-cli]

| Snodo fixture configuration | Inspector option | Version on both transports | Methods verified |
| --- | --- | --- | --- |
| All three dialects | Default | 2025-11-25 | `tools/list`, `tools/call`, `resources/read` |
| All three dialects | `--protocol-era auto` | 2026-07-28 | `tools/list`, `tools/call`, `resources/read` |
| 2025-06-18 only | `--protocol-era legacy` | 2025-06-18 | `tools/call` |

The mixed fixture was adapted from the pinned Python interop fixture to enable
all three dialects and return the selected version from its echo tool. The CLI's
`initialize` smoke check and the tool's reported version agreed on both
transports. The CLI defaults to the legacy era, so use `--protocol-era auto`
when you want it to try modern discovery first.
[Inspector protocol-era configuration][inspector-era]

The following command runs the legacy stdio negotiation check from a Snodo
checkout with the dev build compiled.

```sh
npm exec --yes --ignore-scripts --package=@modelcontextprotocol/inspector@2.21.0 -- \
  mcp-inspector --cli elixir "$PWD/interop/official_python/fixture.exs" \
  --stdio 2025-06-18 --sessions -- --method initialize --protocol-era legacy \
  --format json --quiet --stored-auth-only
```

With the Events interop fixture and `--protocol-era modern`, the CLI also
listed `counter.changed` and `health.changed` on both transports. Polling
`health.changed` preserved the argument `Région 1` in the event data and
advanced the cursor from `before` to `after`.
[Events fixture][inspector-events-fixture]

### MCP Inspector web client

On 2026-12-30, MCP Inspector 2.21.0 ran in headless Chrome 159 with Node.js
26.15.1 on macOS arm64. Its authenticated local proxy connected to a Snodo
fixture over stdio and loopback Streamable HTTP using a read-only catalog.
[Inspector web client][inspector-web-client]

The fixture adapted `examples/35_mcp_apps.exs` at Snodo revision `02fd846`,
enabled all three dialects and enabled sessions for initialize-era requests.
The forecast tool returned the selected protocol version with the requested
city and temperature.

| Inspector setting | Version on both transports | Methods verified |
| --- | --- | --- |
| Auto | 2026-07-28 | `tools/list`, `tools/call`, `resources/read` |
| Legacy | 2025-11-25 | `tools/list`, `tools/call`, `resources/read` |

In all four cases, opening the forecast app fetched `ui://weather/forecast`
and rendered its HTML in the Apps tab's sandboxed frame.

### Visual Studio Code

On 2026-12-28, VS Code 1.151.1 on Debian 13 arm64 used the editor-managed
MCP client over stdio and loopback Streamable HTTP. The extension test
started two workspace MCP servers and invoked an echo tool through the
VS Code tool API outside a chat session. The tool returned the protocol
version selected by Snodo. [VS Code tool API][vscode-tool-api]

Both transports produced the same results against Snodo revision
`9f1ce60`. The HTTP fixtures enabled sessions for the initialize-era dialects.

| Snodo fixture configuration | Negotiation | Methods verified |
| --- | --- | --- |
| All three dialects | `initialize` selected 2025-11-25 | `tools/list`, `tools/call` |
| 2025-06-18 only | `initialize` selected 2025-06-18 | `tools/list`, `tools/call` |
| 2026-07-28 only | `initialize` requested 2025-11-25 and received `-32600` | Initialization rejected |

### Grok Build (formerly Cursor)

On 2026-12-28, Grok Build 3.36.4 on Debian 13 arm64 registered stdio and
loopback Streamable HTTP servers through `vscode.cursor.mcp.registerServer()`
in an extension development window. The check used a fresh profile without
an account and Snodo revision `2addaf7`. The probe recorded the selected
version at `tools/list`. [Grok Build extension API][grok-build-extension-api]

| Snodo fixture configuration | Negotiation on both transports | Methods verified |
| --- | --- | --- |
| All three dialects | `initialize` selected 2025-11-25 | `tools/list` |
| 2025-06-18 only | `initialize` selected 2025-06-18 | `tools/list` |
| 2026-07-28 only | `initialize` requested 2025-11-25 and received `-32600` | Initialization rejected |

The fixtures enabled sessions for the initialize-era dialects. The table
reports runs with outbound networking enabled. Both servers ran in the same
container as Grok Build. With networking disabled, loopback Streamable HTTP
still listed tools on both initialize-era dialects. Grok Build reported a DNS
error for `api2.cursor.sh` while connecting to the stdio server, and the fixture
received no requests. Desktop tool calls still need verification.

### Grok Build CLI

On 2026-12-30, Grok Build CLI 2.0.31 ran on macOS arm64 with an isolated
profile. Both MCP diagnostic commands sent `tools/list` on the successful
connections below. The Snodo fixture at revision `02fddff`
enabled sessions for initialize-era requests. [Grok CLI MCP configuration][grok-build-cli-mcp]

```shell
grok mcp doctor snodo --json
grok mcp list-tools snodo
```

A separate headless run used a scripted loopback Chat Completions endpoint
to request the forecast and check the returned city and protocol. On mixed
fixtures, the HTTP diagnostics used `server/discover`, while the headless
run used `initialize` on both transports.

| Snodo fixture configuration | Diagnostic commands over stdio | Diagnostic commands over Streamable HTTP | Headless tool call on either transport |
| --- | --- | --- | --- |
| All three dialects | 2025-11-25 | 2026-07-28 | 2025-11-25 |
| 2025-06-18 only | 2025-06-18 | 2025-06-18 | 2025-06-18 |
| 2026-07-28 only | `initialize` rejected with JSON-RPC `-32600` | 2026-07-28 | Tool unavailable |

### Grok Build Agent SDK

On 2026-12-30, Grok Build Agent SDK 0.8.8 (MCP TypeScript SDK 1.32.3) ran
on Node.js 26.15.1 on macOS arm64. The SDK registered a Snodo MCP connection
with `advertiseTools: true` and invoked the fixture's forecast tool through
its local CLI without a model turn or API key.
[Agent SDK tool calls][grok-build-agent-sdk-tools]

```shell
agent-sdk tool call forecast --input '{"city":"Région 1"}' --json
```

The Snodo fixture at revision `c123028` recorded the selected protocol at
`tools/list` and `tools/call`. Both stdio and loopback Streamable HTTP used
sessions for initialize-era requests.

| Snodo fixture configuration | Result on both transports |
| --- | --- |
| All three dialects | Listed and called the tool on 2025-11-25 |
| 2025-06-18 only | Listed and called the tool on 2025-06-18 |
| 2026-07-28 only | `initialize` rejected with JSON-RPC `-32600` |

In each successful call, the forecast preserved the city name and returned
the same protocol version that the fixture recorded.

[inspector-web-client]: https://modelcontextprotocol.io/docs/2026-07-28/tools/inspector/web
[go-sdk-release]: https://github.com/modelcontextprotocol/go-sdk/releases/tag/v1.9.1
[go-sdk-http]: https://github.com/modelcontextprotocol/go-sdk/blob/v1.9.1/mcp/streamable.go#L1664-L1687
[rust-sdk-release]: https://github.com/modelcontextprotocol/rust-sdk/releases/tag/rmcp-v3.16.0
[rust-sdk-lifecycle]: https://github.com/modelcontextprotocol/rust-sdk/blob/rmcp-v3.16.0/crates/rmcp/src/service/client.rs#L835-L920
[rust-sdk-discovery]: https://github.com/modelcontextprotocol/rust-sdk/blob/rmcp-v3.16.0/crates/rmcp/src/service/client.rs#L1255-L1300
[java-sdk-release]: https://github.com/modelcontextprotocol/java-sdk/releases/tag/v2.2.1
[java-sdk-client]: https://github.com/modelcontextprotocol/java-sdk/blob/v2.2.1/docs/client-modern.md#modern-or-legacy
[java-sdk-http]: https://github.com/modelcontextprotocol/java-sdk/blob/v2.2.1/mcp-core/src/main/java/io/modelcontextprotocol/client/transport/HttpClientStreamableHttpTransport.java#L929-L947
[swift-sdk-release]: https://github.com/modelcontextprotocol/swift-sdk/releases/tag/1.0.0
[swift-sdk-client]: https://github.com/modelcontextprotocol/swift-sdk/blob/1.0.0/Sources/MCP/Client/Client.swift#L1396-L1403
[swift-sdk-http]: https://github.com/modelcontextprotocol/swift-sdk/blob/1.0.0/Sources/MCP/Base/Transports/HTTPClientTransport.swift#L1255-L1273
[csharp-sdk-release]: https://github.com/modelcontextprotocol/csharp-sdk/releases/tag/v2.5.0
[csharp-sdk-http]: https://github.com/modelcontextprotocol/csharp-sdk/blob/v2.5.0/src/ModelContextProtocol.Core/Client/McpHttpClient.cs#L17-L40
[csharp-sdk-client]: https://github.com/modelcontextprotocol/csharp-sdk/blob/v2.5.0/src/ModelContextProtocol.Core/Client/McpClientOptions.cs#L51-L78
[kotlin-sdk-release]: https://github.com/modelcontextprotocol/kotlin-sdk/releases/tag/0.17.1
[kotlin-sdk-client]: https://github.com/modelcontextprotocol/kotlin-sdk/blob/0.17.1/kotlin-sdk-client/src/commonMain/kotlin/io/modelcontextprotocol/kotlin/sdk/client/VersionNegotiation.kt#L21-L53
[kotlin-sdk-stateful]: https://github.com/modelcontextprotocol/kotlin-sdk/blob/0.17.1/kotlin-sdk-server/src/commonMain/kotlin/io/modelcontextprotocol/kotlin/sdk/server/KtorServer.kt#L235-L241
[kotlin-sdk-stateless]: https://github.com/modelcontextprotocol/kotlin-sdk/blob/0.17.1/kotlin-sdk-server/src/commonMain/kotlin/io/modelcontextprotocol/kotlin/sdk/server/KtorServer.kt#L471-L481
[ruby-sdk-release]: https://github.com/modelcontextprotocol/ruby-sdk/releases/tag/v1.15.0
[ruby-sdk-client]: https://github.com/modelcontextprotocol/ruby-sdk/blob/v1.15.0/lib/mcp/client.rb#L263-L271
[ruby-sdk-legacy]: https://github.com/modelcontextprotocol/ruby-sdk/blob/v1.15.0/lib/mcp/client/http.rb#L686-L747
[ruby-sdk-http]: https://github.com/modelcontextprotocol/ruby-sdk/blob/v1.15.0/lib/mcp/server/transports/streamable_http_transport.rb#L596-L649
[ruby-sdk-session]: https://github.com/modelcontextprotocol/ruby-sdk/blob/v1.15.0/lib/mcp/server/transports/streamable_http_transport.rb#L2377-L2387
[php-sdk-release]: https://github.com/modelcontextprotocol/php-sdk/releases/tag/v0.10.0
[php-sdk-client]: https://github.com/modelcontextprotocol/php-sdk/blob/v0.10.0/src/Client/Builder.php#L68-L85
[php-sdk-fallback]: https://github.com/modelcontextprotocol/php-sdk/blob/v0.10.0/src/Client/Protocol.php#L225-L261
[php-sdk-http]: https://github.com/modelcontextprotocol/php-sdk/blob/v0.10.0/src/Server/Transport/StreamableHttpTransport.php#L508-L547
[php-sdk-session]: https://github.com/modelcontextprotocol/php-sdk/blob/v0.10.0/src/Server/Builder.php#L687-L705
[inspector-cli]: https://github.com/modelcontextprotocol/inspector/blob/2.21.0/clients/cli/README.md
[inspector-era]: https://github.com/modelcontextprotocol/inspector/blob/2.21.0/docs/mcp-server-configuration.md#inspector-specific-per-server-fields
[inspector-events-fixture]: https://github.com/joshrotenberg/snodo/blob/main/interop/official_client/events_fixture.exs

[vscode-tool-api]: https://code.visualstudio.com/api/references/vscode-api#lm.invokeTool
[grok-build-extension-api]: https://docs.grok.com/build/agents-window/extension-api
[grok-build-cli-mcp]: https://docs.grok.com/build/features/mcp-servers
[grok-build-agent-sdk-tools]: https://docs.grok.com/build/agents-window/agent-sdk/reference/tools#call-a-tool-without-a-model-turn
