# Official TypeScript SDK acceptance

These checks exercise Snodo with the official TypeScript client and server
packages pinned in `package.json` and their locked transitive dependencies.
The fixtures cover selected features of protocol **2026-07-28**.

From the repository root:

```sh
ERL_FLAGS='+S 4:4' MIX_ENV=dev mix deps.get
ERL_FLAGS='+S 4:4' MIX_ENV=dev mix compile --warnings-as-errors
(cd integrations/oauth && MIX_ENV=dev mix deps.get && MIX_ENV=dev mix compile --warnings-as-errors)
(cd extensions/events && MIX_ENV=dev mix deps.get && MIX_ENV=dev mix compile --warnings-as-errors)
(cd integrations/plug && MIX_ENV=dev mix deps.get && MIX_ENV=dev mix compile --warnings-as-errors)
npm --prefix interop/official_client ci --ignore-scripts
ERL_FLAGS='+S 4:4' npm --prefix interop/official_client run check
```

The SDK requires Node.js 20 or newer. The interop fixture keeps
`@hono/node-server` on the 2.1 patch line for Node.js 20 compatibility.
[Hono Node adapter version requirements](https://github.com/honojs/node-server/releases/tag/v2.2.0)

CI pins
[Node.js 24.21.0 LTS](https://nodejs.org/en/blog/release/v24.21.0), Elixir 1.20, and
OTP 29. The compatibility workflow runs these checks as a gate and uploads
their output as `official-client-acceptance`, including on check failures.

`npm run check` runs these checks in order:

- `check:baseline`: stdio discovery, tool definition decoding, echo, cancellation,
  and a successful call after cancellation. When discovery omits Events, the
  SDK refuses to list event types or subscribe without sending an
  `events/*` request.
- `check:mrtr`: eight automatically retried workflows over both stdio and native
  Streamable HTTP. These cover tools, resources, prompts, signed state replacement
  and discard, fresh request IDs, changed-argument rejection, form elicitation,
  URL consent that does not imply external workflow completion, and the
  deprecated (SEP-2577) sampling and roots requests, alone and in one result
  next to a form, answered by the client's registered handlers.
- `check:progress`: progress notifications, cancellation, and MRTR, over stdio
  and native HTTP ([PROGRESS.md](PROGRESS.md)).
- `check:oauth`: a server protected by `snodo_oauth`, once over the native
  listener with `Snodo.OAuth.ResourceServer.Native` and once over `snodo_plug`
  on Bandit with the `Metadata` and `Bearer` plugs. `oauth_fixture.exs` also
  runs a loopback authorization server that issues ES256 JWT access tokens and
  serves the JWKS document the resource server fetches; the resource server
  holds no static keys. Over each transport the check covers the SDK's
  `WWW-Authenticate` parsing and protected resource metadata discovery, the
  authorization code flow through an `OAuthClientProvider` (dynamic client
  registration, PKCE `S256`, the `resource` parameter, `state`, `iss`, and
  `finishAuth`), the `client_credentials` grant through
  `ClientCredentialsProvider`, `tools/list` filtered by `ScopePolicy` and its
  `-32003` refusal of a tool that needs `mcp:write`, a refused token
  (401 `invalid_token`, `UnauthorizedError`), and a token without the endpoint
  scope (403 `insufficient_scope`, `InsufficientScopeError`). A third lane
  uses the embedded `Snodo.OAuth.AuthorizationServer` on Bandit. It repeats
  discovery, registration, and the authorization code flow with the
  store-backed verifier, then checks the approved identity and scope policy
  on a real MCP tool call. A second registration reaches the configured
  capacity, and the SDK reports HTTP 503 with `temporarily_unavailable`.
  [TypeScript SDK 2.6.0 OAuth flow](https://github.com/modelcontextprotocol/typescript-sdk/blob/v2.6.0/docs/clients/oauth.md#finish-the-flow-from-the-callback).
- `check:events` uses the SDK's `EventsClientExtension` for catalog discovery,
  poll and push delivery, cursor reset, and cancellation over stdio, native
  HTTP, and Plug on Bandit. The SDK reports a recoverable push error through
  `onerror` and receives the next event on the same stream. A stale poll
  cursor yields a truncated empty batch. The SDK reports the fresh cursor
  through `onGap` and uses it on the next poll to resume delivery. The next
  poll waits for the SDK's two-second floor after a one-second server hint.
  The live poll uses a null cursor and waits for the server's 3.5-second interval
  before polling again, with the SDK floor set to two seconds. It then drains
  two event pages. The HTTP harness omits the normally null cursor from
  the first event page. The SDK still delivers both events and sends null
  on its next poll without reporting a gap. The replay poll also drains an
  empty advancing `hasMore` page before the configured poll floor and waits
  for the floor after an empty truncated page, advancing the cursor in both cases.
  A cursorless `hasMore` page containing only a repeat also waits for the
  floor. Only the original occurrence reaches that iterator, while a second
  subscription with the same arguments receives the same event ID independently.
  A replacement push stream
  can use the released subscription slot, start at the current position with
  a null cursor, and receive live events. A retention gap during that stream
  sends a second `active` with the same subscription ID. The SDK reports the
  new cursor through `onGap` and delivers the next event on the same iterator.
  An additional event type becomes visible during that stream. A fresh
  catalog read includes the new type alongside the original descriptors,
  then the fixture releases an event that arrives on the original iterator
  and push request.
  A separate non-replayable type has a null cursor. Its second `active` keeps
  `truncated` false when the source reports a gap, and the same SDK iterator
  receives the next event without an `onGap` callback.
  Exceeding capacity returns
  the SDK's `resourceExhausted` error. When the fixture removes a type during
  a push subscription, the server sends a termination followed by a final
  `complete` response with the original request and subscription IDs. The SDK
  refreshes the catalog and ends the subscription with `notFound`. For HTTP
  and Plug, an independent reader checks the entire response through EOF.
  A separate HTTP check requests a one-second heartbeat grant and drops
  frames after a heartbeat while the stream stays open. The SDK closes
  the silent stream after three granted intervals and reconnects with
  the heartbeat cursor. The same iterator receives the resumed event.
  The cursorless case reconnects with explicit null and reports one
  `onGap(null)` before the resumed event.
  Native HTTP and Plug each keep three push streams active while answering a
  catalog request with a one-slot request executor and no queue. A tool-list
  change reaches a separate `subscriptions/listen` response. The three original
  push responses carry only their own Events notifications, deliver a distinct
  fixture event after the tool-list change, and release their sources on cancellation.
  The HTTP checks verify a Base64 `Mcp-Name` for the Unicode poll event and a
  JSON refusal when the decoded name differs. They also observe Unicode
  `Mcp-Param-Region` headers and verify that delayed header and authorization
  refusals use JSON responses. The fixture emits heartbeats while idle so Plug can
  detect a cancelled response on its next write. The SDK's standalone
  receiver verifier also checks
  signed event and control bodies, retries, secret rotation, and rejection
  when the signed body bytes change. A separate webhook lifecycle check uses
  the SDK to subscribe over HTTP and receive a signed event through a
  loopback receiver. It refreshes once while the acknowledgement is withheld
  and again after the worker advances its safe cursor. A signed gap control
  reports the fresh cursor through `onGap`, which the client sends on its
  next refresh of the same lease. The fixture verifies that unsubscribe
  removes both the lease and its worker.
  A cursorless webhook grants a null cursor and delivers a signed occurrence
  with a null cursor. The SDK refreshes the same lease before expiry and sends
  an explicit null cursor after delivery.
  When the catalog hides an event before a scheduled webhook refresh, the
  refresh returns `NotFound` with `kind: "event"`. The SDK relists the catalog
  and ends the iterator. The fixture verifies that the original lease expires
  on schedule and releases its worker.
  Explicit event retirement removes the lease, stops its worker, and sends a
  signed `NotFound` termination to the approved callback. The SDK relists
  the catalog and ends the iterator before attempting a refresh. A retry
  check rejects the initial notice, checks the retry's message ID and new
  timestamp, and verifies that the SDK processes the signed retry.
  A separate run delivers a signed termination to the approved callback.
  The SDK ends the iterator with `forbidden` without refreshing the old
  lease. A fresh subscribe is also denied while access is revoked.
- `check:events-server` runs `Snodo.Client` against the official TypeScript
  server 2.6.0 and Node adapter 2.1.3. It checks discovery, initial and replay
  polls, and two concurrent push streams over stdio and loopback HTTP. For
  an event without replay, two sets of arguments each get an empty initial
  batch, a live event on the next poll, and an empty batch after delivery.
  The initial request omits the cursor and later requests send an explicit
  null. Each response returns a null cursor. The HTTP check observes Snodo's
  Base64 `Mcp-Name` on a Unicode poll and on both concurrent Unicode push
  requests. Each push carries an `Mcp-Param-Region` header matching its own
  argument. A poll for the annotated event without the advertised schema
  returns `-32020`. The server reports the
  targeted source release when
  HTTP closes its stream or stdio sends cancellation with the original
  request ID. The surviving stream receives a new event after the first
  source closes. A separate HTTP check forwards a heartbeat, then discards
  subsequent SSE frames while the stream stays open. After three granted
  heartbeat intervals of silence, the caller closes the old stream, waits
  for the server to release it, and opens a new one using the heartbeat
  cursor. A cursorless stream reconnects with an explicit null. When a
  breaking payload schema replacement ends an HTTP push stream, the caller
  receives `unsupported` with reason `schema_changed`, refreshes the catalog,
  and opens a stream with a null cursor to receive an event under the new schema.
  Against a server whose discovery omits Events, the Snodo push helper
  returns a capability error without sending any Events request.
  [TypeScript SDK 2.6.0 Events server](https://github.com/modelcontextprotocol/typescript-sdk/blob/v2.6.0/docs/servers/events.md).

Successful checks print JSON summaries. An assertion or process error fails the
command; the workflow does not suppress failures. MRTR fixtures bind HTTP to
loopback on an ephemeral port, stop on stdin EOF, and never open the elicitation
URL or make public service calls. The framework checks do not need a database or
the sibling application repository. Frozen external conformance scenarios live
in a separate [evidence lane](../../conformance/README.md).

Individual checks can be selected after changing to this directory:

```sh
npm run check:baseline
npm run check:mrtr -- --stdio
npm run check:mrtr -- --http
npm run check:oauth -- --native
npm run check:oauth -- --plug
npm run check:oauth -- --embedded
npm run check:events -- --stdio
npm run check:events -- --http
npm run check:events -- --plug
npm run check:events -- --concurrent-push
npm run check:events -- --silent-push
npm run check:events -- --silent-push-cursorless
npm run check:events -- --webhook
npm run check:events -- --webhook-routes
npm run check:events -- --webhook-removal
npm run check:events -- --webhook-retirement
npm run check:events -- --webhook-retirement-retry
npm run check:events -- --webhook-cursorless
npm run check:events-server
```

`SNODO_ELIXIR` selects the Elixir executable. A wrapper script should `exec`
Elixir so the fixture timeout can stop it. `SNODO_EBIN` overrides the default
`_build/dev/lib/snodo/ebin` directory. The OAuth fixture loads every
application under `integrations/oauth/_build/dev/lib`, or under
`$MIX_BUILD_PATH/lib` when `MIX_BUILD_PATH` is set; `SNODO_OAUTH_BUILD` overrides
that directory. The Events fixtures use
`extensions/events/_build/dev/lib/snodo_events/ebin` and, for Plug,
`integrations/plug/_build/dev/lib`. Set `SNODO_EVENTS_EBIN` and
`SNODO_PLUG_BUILD` to override those paths.

## Optional target-application acceptance

This optional check runs the real `hexpm-mcp` server callbacks with seeded
cache entries and loopback service URLs. It uses the pinned TypeScript client
and MCP `2026-07-28` over stdio and native Streamable HTTP. On each transport
it checks the 24-tool catalog across three pages, successful tool calls,
domain failures and invalid arguments, six prompt renders, two completions,
one automatically resumed review prompt, and five resource reads. The HTTP
check also verifies sessionless operation and fixture shutdown.

Build the target application in the Mix dev environment. The fixture defaults
to a sibling `hexpm-mcp` checkout. Set `HEXPM_MCP_PROJECT` to select another
checkout and `HEXPM_MCP_BUILD_PATH` if its build directory differs from
`_build/dev`. From the snodo repository root, run:

```sh
npm --prefix interop/official_client ci --ignore-scripts
npm --prefix interop/official_client run check:hexpm
```

Pass `-- --stdio` or `-- --http` to run one transport. The check is separate
from `npm run check` and CI because the application lives in a separate
repository. Its assertions cover the seeded loopback workflow.
