# Snodo Events

This development package serves SEP-3415 event discovery and polling on
MCP 2026-07-28. Use it as a Mix path dependency. The application supplies
event data, cursors and access decisions.

```elixir
descriptor = %{
  "name" => "counter.changed",
  "description" => "Fires when the counter changes",
  "inputSchema" => %{"type" => "object"},
  "payloadSchema" => %{"type" => "object", "properties" => %{"count" => %{"type" => "integer"}}}
}

extensions = [
  Snodo.Extensions.Events.extension(
    events: [
      {descriptor, authorize: &MyApp.Events.authorize/2, poll: &MyApp.Events.poll/2}
    ]
  )
]
```

Pass `extensions` to the server DSL or `Snodo.Server.Runtime.new/1`.
Descriptors use their name as the description when omitted. Use remote
function captures for callbacks configured through the server DSL.

## Callbacks

- `authorize.(arguments, context)` returns `:ok` or `:forbidden`. It runs
  for every poll before the source reads, including polls from clients that
  omit the Events capability.
- `visible?.(context)` is optional and defaults to true. Return false to
  hide the descriptor from the catalog and answer polls for it as unknown.
- `poll.(request, context)` returns `{:ok, batch}` or
  `{:error, %Snodo.Error{}}`. The request has string keys `"name"`,
  `"arguments"`, `"cursor"`, `"maxAgeMs"`, and `"maxEvents"`. For a null
  cursor, return an empty `"events"` list and a fresh cursor at the current
  position. The extension gives `"maxAgeMs"` a nil value in this case.
  For replay, honor `"maxAgeMs"` when present and return at most
  `"maxEvents"` entries. Advance the string cursor to the position through
  the returned page, and set `"hasMore"` when entries remain. Set
  `"truncated"` when the saved position has expired. The extension also
  filters timestamps below the replay floor and marks those batches as
  truncated. Keep cursors scoped
  to the caller, event name and arguments so they can be interpreted safely
  when the same source serves multiple subscriptions.
- A batch has `"cursor"` and `"events"`. Each event has a stable string
  `"eventId"`, an ISO 8601 `"timestamp"` with an offset, and object-valued
  `"data"`. The extension sets the name from the descriptor. The batch
  may include `"hasMore"`, `"truncated"`, and `"nextPollMs"`.

## Limits and errors

The catalog page size defaults to 100. A listing cursor expires when the
visible catalog or page size changes. The poll cap defaults to 100 and
reduces larger requested counts to that value. An oversized batch, invalid
payload or cursor, or stalled cursor when there are available events returns
`-32603`. The default polling hint is 30,000 ms. Set `:page_size` and
`:max_events` on the extension entry to choose other positive values.

The default `Snodo.Schema.Validator.Basic` validates the supported JSON
Schema subset. Set `:validator` for application-specific schema validation.
An unknown or hidden event returns `-32023`. Authorization refusal returns
`-32024`. Invalid request arguments return `-32602`.

Streamable HTTP requires a matching `Mcp-Name` on polls and returns
HTTP 400 with `-32020` when it is missing or mismatched. For a visible event,
an `x-mcp-header` annotation in its `inputSchema` requires a matching
`Mcp-Param-*` header for the corresponding argument. Clients omit the header
for absent or null values and may omit it for integers outside JavaScript's
safe range. The event's schema still applies to the argument. A malformed
header or a missing or mismatched required mirror returns HTTP 400 with
`-32020`. Polls use a JSON
response so the transport can send that status after the visibility check.
Stdio and direct requests use the arguments in the request body.
Polling uses a replay source with string cursors.
