# Events push client scope, 2026-12-27

[#428](https://github.com/joshrotenberg/snodo/issues/428) tracks Events for
MCP 2026-07-28. Snodo serves push over stdio and Streamable HTTP. The
client compatibility job checks discovery and polling against the pinned
TypeScript server. [Reverse Events check](../../interop/official_client/README.md)

## Evidence

A local loopback probe used the TypeScript client and server at 2.6.0
and the Node adapter at 2.1.3, the versions in the tower-mcp SDK matrix.
A push subscription to an annotated event sent `Région 1` and started
at cursor `before`. On both transports the server first sent
`notifications/events/active` with a 30,000 ms heartbeat grant. The
next frame delivered the event and cursor `after`. Both frames carried
the `events/stream` request ID. [Tower-mcp SDK matrix](https://github.com/joshrotenberg/tower-mcp/pull/1799)
[TypeScript Events client](https://github.com/modelcontextprotocol/typescript-sdk/blob/v2.6.0/docs/clients/events.md)

At [`3e66e82`](https://github.com/joshrotenberg/snodo/commit/3e66e827d06d0262155354ce5288eedc9c1f3eed),
`Snodo.Client.request/4` sent the same push request and returned
`-32001` while waiting for the terminal result. The connection could
still list events after the timeout on each transport. The existing
`listen/3` opens `subscriptions/listen` and uses a different
acknowledgement shape. [Client request and listen entry points](../../lib/snodo/client.ex)

## Decision

Start with an explicit push opener in the Events package for stdio and
Streamable HTTP. Verify that discovery advertises Events for the selected
revision and that the chosen descriptor offers push. Use the descriptor's
input schema for the existing HTTP argument mirrors. Return
`{:ok, subscription}` with the initial grant in `subscription.accepted`.
The application consumes subsequent notifications through the existing
demand-based handle, manages liveness and reconnection, and explicitly
closes the stream.

Keep the shared request-stream startup, buffering and cancellation in
the client transports. Give the stream opener a method and an
acknowledgement decoder owned by the extension. Use a separate optional
transport callback for the new path so existing custom transports can
continue implementing `listen/3` for core subscriptions. A transport
without the new callback reports a local transport error. Direct
transport support can reuse its existing stream worker once it
accepts the extension's acknowledgement shape.
[Client transport contract](../../lib/snodo/client/transport.ex)
[Direct stream worker](../../lib/snodo/client/direct/stream.ex)

## First implementation

1. Use the existing HTTP request policy, authorization path, and
   `Mcp-Name` and `Mcp-Param-*` header generation for the new opener.
   Use the stdio connection's subscription table for concurrent streams.
   Apply the opening deadline until a valid acknowledgement with the
   matching request ID arrives. Ignore frames from other streams. Return
   a matching JSON-RPC error to the opener.
2. Decode the first matching `notifications/events/active` as the
   grant. Accept both missing and null cursors. Deliver later active
   frames and the event, heartbeat, and recoverable error notifications
   in order. A later active frame can signal a gap. Deliver a matching
   termination notification after earlier queued frames and close locally
   with its error even if the server omits the final result. Preserve
   the existing dropped-event signal when the demand buffer fills.
3. Close the HTTP response stream on client cancellation. On stdio
   send `notifications/cancelled` with the request ID. Client cancellation
   ends local delivery even if the server sends no final result. Keep
   the granted heartbeat and wire cursors visible to the caller.
   [SEP-3415 push lifecycle](https://modelcontextprotocol.io/seps/3415-events-extension#push-mode)

An automatic reconnecting Events client can build on this opener. On
HTTP it can detect silence after three granted heartbeat intervals and
resume from the last processed cursor. A heartbeat or gap advances the
saved cursor only after earlier delivered events have been handled. On
stdio, end of file signals loss of the connection. This policy belongs in
the Events layer with duplicate handling and delivery-mode fallback.
[TypeScript SDK cursor queue](https://github.com/modelcontextprotocol/typescript-sdk/blob/v2.6.0/packages/client/src/ext/events/subscription.ts)
[SEP-3415 cursor lifecycle](https://modelcontextprotocol.io/seps/3415-events-extension#cursor-lifecycle)

## Acceptance

Extend the pinned TypeScript server fixture with a push event. Verify
discovery, the matched active grant, Unicode arguments, and the replayed
event and cursor on both transports. Observe the HTTP response abort and
the stdio cancellation with the original request ID. Verify that the
source releases the targeted subscription, the client closes locally
without a final result, and the connection still accepts requests.

In protocol fixtures, exercise startup refusal, expiry before an active
frame, activity past the normal request deadline, a later active frame
signalling a gap, and a missing cursor. Open two stdio streams with
different request IDs. Terminate one without a final response and verify
that its handle closes while the other continues.
