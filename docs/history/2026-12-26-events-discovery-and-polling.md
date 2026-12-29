# Events discovery and polling, 2026-12-26

The [November decision](2026-11-19-events-extension.md) deferred implementation
while an SDK reference and upstream conformance scenarios were in development.
The official TypeScript SDK now ships experimental client and server support
in [2.6.0](https://github.com/modelcontextprotocol/typescript-sdk/releases/tag/v2.6.0).
The [Python SDK 2.4.1](https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/examples/stories/events/README.md)
tracks Events as future work.
The proposed upstream [server](https://github.com/modelcontextprotocol/conformance/pull/521)
and [client](https://github.com/modelcontextprotocol/conformance/pull/541)
scenarios are still open. [Issue #428](https://github.com/joshrotenberg/snodo/issues/428)
tracks the extension.

## Decision

Develop discovery and polling first in a `snodo_events` sibling for
`2026-07-28`. Advertise `io.modelcontextprotocol/events` and register
`events/list` and `events/poll` when the extension is installed and enabled.
The catalog lists `poll` for event types served in this phase. Event data and
cursor interpretation belong to the application's event source. A poll
supplies all the inputs the server needs to answer it. Push, catalog change
notifications, and webhook delivery are subsequent work.

## Evidence

A local probe used the published TypeScript client and server at 2.6.0. The
server advertised `io.modelcontextprotocol/events` with empty settings. A client
that declared no Events capability listed `counter.changed` and polled it over
Streamable HTTP on a loopback listener. The first poll used a null cursor and
returned an empty batch with a cursor. Passing that cursor into the next poll
returned `counter-1` and advanced the cursor. Both poll requests carried
`Mcp-Name: counter.changed`. The SDK's
[poll tests](https://github.com/modelcontextprotocol/typescript-sdk/blob/v2.6.0/packages/server/test/ext/events/poll.test.ts#L44)
also cover an omitted initial cursor and replay result shaping.

Against Snodo at
[`9f265d7`](https://github.com/joshrotenberg/snodo/commit/9f265d799a817ec995120b5acc9756b738470142)
over stdio, the same client version connected using `2026-07-28` with its
Events extension enabled. It reported Events as unavailable, and a direct
`events/list` request returned `-32601`.

## Implementation order

1. Add an opt-in extension route policy for server advertisement. The
   [registry](https://github.com/joshrotenberg/snodo/blob/9f265d799a817ec995120b5acc9756b738470142/lib/snodo/extension/registry.ex#L490)
   currently requires a negotiated client declaration before dispatch. Events
   makes that declaration optional, so its routes need to admit requests when
   the server advertises Events for the selected version. Keep envelope and
   operation validation in the route path. Cover both client declaration
   states, an unadvertised extension, the initialize-era dialects, and a
   route that still requires bilateral negotiation.
2. Implement a paginated catalog and bounded polling against an
   application-owned event source. Authorize the principal, event name, and
   arguments on every poll before reading the source, including requests
   without a client Events declaration. Test denied access, null and omitted
   cursors, cursor advancement, truncation, and `hasMore`.
3. Validate the HTTP `Mcp-Name` and `Mcp-Param-*` headers against the request
   and the named event's input schema. The current HTTP schema lookup is
   tool-specific. Use the catalog's visibility policy before returning
   schema-dependent header errors. Give concealed and unknown event names
   the same response. For a visible event, require HTTP 400 with `-32020`
   when a required mirror is missing or mismatched. Cover a tool with the
   same name as an event. Keep literal protocol vectors for the response
   shapes, verify both transports with the pinned TypeScript client, and add
   the upstream lanes when they can be pinned.
