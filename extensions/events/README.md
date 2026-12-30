# Snodo Events

This development package serves SEP-3415 event discovery, polling, push,
and opt-in webhook delivery on MCP 2026-07-28. Use it as a Mix path
dependency. The application supplies event data, cursors and access decisions.

```elixir
descriptor = %{
  "name" => "counter.changed",
  "description" => "Fires when the counter changes",
  "inputSchema" => %{
    "type" => "object",
    "required" => ["region"],
    "properties" => %{"region" => %{"type" => "string", "x-mcp-header" => "Region"}}
  },
  "payloadSchema" => %{"type" => "object", "properties" => %{"count" => %{"type" => "integer"}}}
}

extensions = [
  Snodo.Extensions.Events.extension(
    events: [
      {descriptor,
       authorize: &MyApp.Events.authorize/2,
       poll: &MyApp.Events.poll/2,
       push: {MyApp.Events.PushSource, store: MyApp.Events}}
    ]
  )
]
```

Pass `extensions` to the server DSL or `Snodo.Server.Runtime.new/1`.
Descriptors use their name as the description when omitted. Use remote
function captures for callbacks configured through the server DSL. Each
descriptor needs at least one delivery mode. Set `:poll` for a poll
callback, `:push` for a push source, or `webhook: true` with
[webhook routes configured](#webhook-request-routes).

## Catalog changes

Set `list_changed: true` on `Events.extension/1` and configure the runtime's
`:subscription_source`, such as `Snodo.Subscription.Hub.source(hub)`.
With an explicit `:capabilities` map, advertise `%{"listChanged" => true}` at
`capabilities["extensions"]["io.modelcontextprotocol/events"]`.
When application state changes which descriptors are visible, publish
`Snodo.Extensions.Events.list_changed_event()` through that source.
Publish only to the audience whose catalog can change. A hub broadcasts to
all matching listeners, so use a source that can scope delivery when the
change is private to a tenant.

Snodo advertises `listChanged: true` in discovery. Clients declare
`io.modelcontextprotocol/events` and request `%{"eventsListChanged" => true}`
via `Snodo.Client.listen/3`. Once the server acknowledges the filter, the
client receives `notifications/events/list_changed` on that subscription and
can call `events/list` to refresh. The notification carries the subscription
ID in `_meta`.

## Callbacks

- `authorize.(arguments, context)` returns `:ok` or `:forbidden`. It runs
  before the source reads or opens a stream, including for clients that omit
  the Events capability.
- `visible?.(context)` is optional and defaults to true. Return false to
  hide the descriptor from the catalog and answer delivery requests as unknown.
- `poll.(request, context)` returns `{:ok, batch}` or
  `{:error, %Snodo.Error{}}`. The request has string keys `"name"`,
  `"arguments"`, `"cursor"`, `"maxAgeMs"`, and `"maxEvents"`. Return at most
  `"maxEvents"` entries.
- A batch returns `"events"` and a cursor according to its replay policy.
  Each event has a stable string
  `"eventId"`, an ISO 8601 `"timestamp"` with an offset, and object-valued
  `"data"`. The extension sets the name from the descriptor. The batch
  may include `"hasMore"`, `"truncated"`, and `"nextPollMs"`.

### Polling with replay

Use `poll: &MyApp.Events.poll/2` for polling with replay. On a null request
cursor, return an empty `"events"` list and a fresh string cursor at the
current position. Snodo supplies nil for `"maxAgeMs"` in this case.

On replay, honor `"maxAgeMs"` when present and advance the string cursor
through the returned page. Set `"hasMore"` when entries remain and
`"truncated"` when the saved position has expired. Snodo also filters
timestamps below the replay floor and marks those batches as truncated.
Keep cursors scoped to the caller, event name, and arguments.

### Polling without replay

Configure `poll: {:live, &MyApp.Events.poll/2}` for a source that delivers
events as they happen. Snodo supplies nil for `"cursor"` and `"maxAgeMs"`
regardless of the requested replay position and age. Return nil or omit
`"cursor"` in the batch. The response carries a null cursor. A live batch
can set `"hasMore"` to ask the client to drain queued events, and its
`"truncated"` flag stays false.

The callback owns the poll lease. Key it by the authorized principal, event
name, and subscription arguments. Return an empty batch when starting or
restarting an expired lease, then deliver only events that arrived since it
started. Bound the lease lifetime and queued data, and serialize concurrent
polls that share a lease. Use `"nextPollMs"` to give clients time to poll again
before the lease expires. Snodo runs the event's authorization callback on
each poll.

## Polling from Snodo.Client

For Streamable HTTP, pass the Events extension to supply the `Mcp-Name`
header. When the descriptor uses `x-mcp-header`, pass its advertised input
schema so the client also mirrors those arguments into `Mcp-Param-*` headers.

```elixir
alias Snodo.Client
alias Snodo.Extensions.Events

{:ok, %{"events" => descriptors}} = Client.request(client, "events/list")
event = Enum.find(descriptors, &(&1["name"] == "counter.changed"))
params = %{"name" => event["name"], "arguments" => %{"region" => "Région 1"}}

{:ok, batch} =
  Client.request(client, "events/poll", params,
    extension: Events,
    argument_schema: event["inputSchema"]
  )
```

Save a string `batch["cursor"]` and pass it as `"cursor"` on the next poll.
With a null cursor, continue polling with an omitted or null cursor.

## Push from Snodo.Client

After discovery advertises `io.modelcontextprotocol/events`, choose a push
descriptor from `events/list`. `Snodo.Extensions.Events.Client.open_push/4`
checks the server's advertisement and uses the descriptor's input schema
to send the HTTP argument mirrors. The same call opens a stream over stdio
or from an in-process direct client.

```elixir
alias Snodo.Client
alias Snodo.Client.Subscription
alias Snodo.Extensions.Events.Client, as: EventsClient

{:ok, %{"capabilities" => %{"extensions" => %{"io.modelcontextprotocol/events" => _}}}} =
  Client.discover(client)

{:ok, %{"events" => descriptors}} = Client.request(client, "events/list")
event = Enum.find(descriptors, &(&1["name"] == "counter.changed"))

{:ok, subscription} =
  EventsClient.open_push(client, event, %{"region" => "Région 1"}, cursor: saved_cursor)

try do
  %{"heartbeatMs" => granted_interval} = subscription.accepted
  next = Subscription.next(subscription, trunc(granted_interval * 3))
  {subscription.accepted["cursor"], next}
after
  Subscription.close(subscription)
end
```

Process each notification before saving its cursor. A later active
notification with `"truncated" => true` reports a gap. Recoverable errors
arrive as `notifications/events/error`. A termination arrives as
`notifications/events/terminated` followed by a closed handle. On HTTP,
the caller can use the granted heartbeat to decide when to reopen a quiet
stream. On stdio, EOF signals loss of the connection. With a direct client,
the stream belongs to the calling process and closes when its owner exits.

## Push sources

A push source implements `Snodo.Extensions.Events.PushSource`. Its
`open(request, context, options)` receives the event name, arguments,
cursor, replay age limit, and granted heartbeat interval as string-keyed
request fields. Open returns `{:ok, %{"cursor" => cursor}, handle}` or an
error. Set `"truncated" => true` when replay starts after the requested
position, including when applying `"maxAgeMs"` moves the start forward.
A null request cursor starts at the source's current position. A source
without history returns a null cursor for the lifetime of the stream.
An active notification with a null cursor carries `"truncated" => false`.

`next(handle, options)` may block for another event. Return one of:

| Item | Result |
| --- | --- |
| `{:event, occurrence}` | An event notification. Include the position after this event in `"cursor"`. |
| `{:position, cursor}` | A heartbeat with a new safe-to-persist position when no event matched. |
| `{:gap, cursor}` | A new active notification with a reset cursor. A replay cursor carries `"truncated" => true`. |
| `{:error, error}` | A recoverable error notification carrying a `Snodo.Error`. The next pull continues the stream. |
| `{:terminated, error}` | A termination notification carrying a `Snodo.Error`, followed by stream completion. |
| `:closed` | Graceful stream completion. |

Push occurrences use the same payload fields and schema as poll occurrences.
A push request has one event source, so every notification carries its
request ID as the subscription ID. The server sends a heartbeat with the
last position when the source has not produced another message within the
granted interval. The default is 30,000 ms. Requested intervals are clamped
to 1,000–30,000 ms.

`close(handle, reason, options)` releases the source once. Streamable HTTP
clients cancel by closing their request stream. Stdio clients send
`notifications/cancelled` with the stream's request ID.

## Subscribing to webhooks from Snodo.Client

Use `Snodo.Extensions.Events.Client.subscribe_webhook/3` to subscribe or
refresh a webhook. It checks the server's Events advertisement and
applies the routing policy for the request. Choose a descriptor with
`"webhook"` in its delivery modes and pass its input schema for HTTP
argument mirrors.

```elixir
alias Snodo.Extensions.Events.Client, as: EventsClient

params = %{
  "name" => descriptor["name"],
  "arguments" => arguments,
  "delivery" => %{"mode" => "webhook", "url" => callback_url, "secret" => signing_secret},
  "cursor" => cursor
}

{:ok, grant} =
  EventsClient.subscribe_webhook(client, params, argument_schema: descriptor["inputSchema"])
```

The grant and webhook payload cursors track the server's delivery watermark,
which can advance past permanently abandoned deliveries. To recover
unprocessed events when recreating a replayable subscription, use a source
position through which processing is known to be durable. If recovery
starts from an earlier known-safe position, deduplicate repeated events by
event ID within that subscription.

Refresh before `grant["refreshBefore"]` when it contains a timestamp.
Refresh with the same event name, arguments, and callback URL under the
same principal. To remove the subscription,
call `EventsClient.unsubscribe_webhook/3` with the same name, arguments,
and a `"delivery"` object containing the callback URL. Pass the same
`:argument_schema` on HTTP so the unsubscribe request carries the
argument mirrors.

## Signed webhook messages

The TypeScript SDK 2.6.0 server verifies callbacks with a challenge.
Snodo's webhook admission uses an operator-approved HTTPS callback URL
for each authenticated principal. The application supplies the HTTP sender.
[TypeScript SDK 2.6.0 webhook setup](https://github.com/modelcontextprotocol/typescript-sdk/blob/v2.6.0/docs/servers/events.md#deliver-events-to-webhooks)

`Snodo.Extensions.Events.Webhook.Message` builds the POST body and headers
for an Events webhook sender. It accepts an occurrence or one of the
verification, gap, and termination control envelopes.

For replayable events, supply the delivery watermark as the cursor.
`Snodo.Extensions.Events.Webhook.Watermark` tracks this position for one
live subscription. Register each delivery in upstream order, then record
the cursor after the complete batch with `Watermark.advance/2`. Call
`Watermark.settle/2` when a delivery is acknowledged or permanently
abandoned. Use `Watermark.cursor/1` for refresh responses and in new
messages. The builder preserves that cursor in the supplied payload.

The tracker retains up to 256 delivery entries, including completions
waiting behind an earlier pending event. At capacity `track/1` returns
`{:error, :delivery_limit}`. Dispatch and settle admitted deliveries
while registering a large batch so the tracked prefix can free capacity.
Record the batch cursor after registering its last occurrence.
[SEP-3415 webhook event delivery](https://modelcontextprotocol.io/seps/3415-events-extension#webhook-event-delivery)

```elixir
alias Snodo.Extensions.Events.Webhook.Message

{:ok, message} = Message.new(subscription_id, %{"type" => "gap", "cursor" => "current"})
{:ok, attempt} = Message.sign(message, delivery_secret)
```

Send `attempt.body` with `attempt.headers` without rewriting the JSON.
Reuse the message and call `sign/2` again for each retry. The message ID
and body stay fixed, and each signing attempt reads the current timestamp.
During secret rotation pass `previous_secret: old_secret` to `sign/3` for
a second signature. The encoded body limit is 256 KiB.
[SEP-3415 signature scheme](https://modelcontextprotocol.io/seps/3415-events-extension#webhook-security)

### Verified webhook subscriptions

`Snodo.Extensions.Events.Webhook.SubscriptionKey` derives a stable ID
from the authenticated principal, exact HTTPS URL, event name, and
canonical JSON arguments. The encoded key limit is 16 KiB.
Numeric arguments must be within ±(2^53 - 1), the interoperable
JSON range. Otherwise the key returns `{:error, :invalid_key}`.
Identity compares decoded values, so fractional literals that decode to
the same binary64 number share an identity.

`Snodo.Extensions.Events.Webhook.SubscriptionStore` holds finite leases
in memory. Start it under supervision. Authenticate and authorize the
caller and verify the callback before calling `put_verified/4`.

```elixir
alias Snodo.Extensions.Events.Webhook.{SubscriptionKey, SubscriptionStore}

{:ok, key} = SubscriptionKey.new(principal, verified_url, event_name, arguments)
{:ok, _action, record} = SubscriptionStore.put_verified(store, key, secret, ttl_ms)
```

The store grants one hour when the TTL is omitted or nil and clamps
explicit suggestions to one minute through one hour. The returned
`refresh_before` is the grant. Creation and refresh use the same scoped
key. A refresh with a changed secret retains the previous one for five
minutes or until the lease expires. Call `SubscriptionStore.sign/3`
with the record held when the delivery was queued and the same message
on each attempt. It uses the live lease's latest secrets and rejects
attempts for an expired or replaced lease.

The store defaults to 1,024 subscription slots. Set `:limit` when
starting the store to change it. A new subscription at capacity
returns `{:error, :subscription_limit}`. Expired records are inaccessible
and swept at one-minute intervals. An abandoned replacement worker holds
its slot until it stops, including after the prior subscription has expired.
Clients recreate subscriptions by refreshing after a store restart. The
sender tracks the cursor separately
with `Watermark`.

`Snodo.Extensions.Events.Webhook.Admission` combines event authorization
with a server-configured allowlist of approved `{principal, url}` pairs.
Use it when an operator has confirmed that the exact callback URL accepts
deliveries for that principal:

```elixir
alias Snodo.Extensions.Events.Webhook.Admission

admission =
  Admission.new!(store,
    get_principal: &MyAuth.authenticated_principal/1,
    authorize: &MyEvents.authorize_subscription/3,
    allowlist: [{principal, verified_url}]
  )

{:ok, action, record} = Admission.subscribe(admission, subscribe_params, context)
```

The resolver reads a trusted identity from the request context. The
authorization callback validates the event and arguments. Admission
requires an exact HTTPS URL match for both creation and refresh,
including the path and query. Unapproved callbacks return `-32027`.
Unauthenticated or unauthorized calls return `-32024`.
`Admission.unsubscribe/3` only removes the authenticated principal's
matching lease and returns `-32023` when it is absent.

### Delivery attempts

`Snodo.Extensions.Events.Webhook.Delivery.attempt/4` rechecks access,
signs through the live lease, and passes the signed POST to an
application-supplied HTTP sender:

```elixir
alias Snodo.Extensions.Events.Webhook.Delivery

Delivery.attempt(store, record, message,
  authorize: &MyEvents.authorize_webhook_delivery/1,
  send: &MyWebhookSender.post/2
)
```

The authorization callback checks the current access and receiver consent
for the subscription key. The sender connects directly to an IP validated
for that attempt, preserves the original HTTP Host and TLS server name,
and follows no redirects. It sends the supplied bytes and bounds connection
and response time. It returns the final status or a classified connection
failure. [SEP-3415 delivery profile](https://modelcontextprotocol.io/seps/3415-events-extension#webhook-security)

A 2xx result acknowledges the message. A 410 or 413 abandons it, with
413 reported as `:payload_too_large`. Settle acknowledged and permanently
abandoned deliveries in the watermark tracker, and use 413 to mark a gap
for a replayable event. Keep retryable failures pending within the
application's retry limit. A sender exception or exit counts as
`:connection_refused`. The application owns source lifecycle and retry
scheduling.

### Bounded webhook retries

`Snodo.Extensions.Events.Webhook.RetryQueue` combines the watermark with
a per-lease retry schedule. Enqueue occurrences in upstream order and
record the batch cursor after enqueuing the last event. Take due work with
`take_due/2`, pass its message and original lease record to
`Delivery.attempt/4`, and apply the result with `complete/4`. Keep one
queue per lease and serialize these state transitions in its owner.

The queue caps retained deliveries at 256. It retries after 5, 30, 120,
and 300 seconds, for at most five attempts within ten minutes from the
first attempt. Pass monotonic milliseconds to the queue. If the owner
suspends delivery, stop taking work and use a clock that excludes the
suspended time.

Each retry reuses the encoded body and message ID. Acknowledgements,
permanent failures, and exhausted retries settle their delivery entries.
The cursor advances only after preceding deliveries settle. Monitor
delivery workers and report a retryable timeout when a worker exits
without an outcome. `take_due/2` includes outstanding worker deadlines
in its wake-up time and returns an expired worker's attempt reference so
the owner can cancel it. Late results for an expired reference are ignored.
[SEP-3415 webhook event delivery](https://modelcontextprotocol.io/seps/3415-events-extension#webhook-event-delivery)

### Supervised delivery worker

`Snodo.Extensions.Events.Webhook.Worker` owns a retry queue for a live
lease. Start it under supervision with the store, admitted record, initial
cursor, and the authorization and sender callbacks from `Delivery`.

```elixir
alias Snodo.Extensions.Events.Webhook.Worker

options = [
  store: store,
  record: record,
  cursor: initial_cursor,
  authorize: &MyEvents.authorize_webhook_delivery/1,
  send: &MyWebhookSender.post/2
]

{:ok, worker} = DynamicSupervisor.start_child(supervisor, {Worker, options})
:ok = Worker.enqueue(worker, occurrence)
:ok = Worker.checkpoint(worker, source_cursor)
```

One worker attaches to a lease on the store's node. It runs one POST at
a time and defaults to a five-second attempt timeout. Timeouts cancel the
attempt task and enter the retry schedule. Read the safe resume point with
`Worker.cursor/1`.
Set `:observer` to receive attempt decisions for reporting delivery loss.
When the delivery authorizer returns `:forbidden`, the worker removes its
lease, skips the sender, and reports `{:failed, :forbidden}` before stopping.
A later authorized subscribe starts a fresh lease.
Refreshing a lease keeps its worker and queue. Deletion, expiry, or loss
of the store stops the worker and cancels active work. Unsubscribe waits
up to five seconds for the worker to stop. A shutdown that cannot be
confirmed returns an internal error. Direct calls to `Admission.unsubscribe/3`
include the removed record in the local error cause for source cleanup. If
an abandoned replacement is still stopping, that cause also carries the
replacement worker's PID. The worker accepts occurrences of the subscribed event
and bounds each attempt by its remaining retry window. The application
feeds the source and owns the HTTP sender.
The sender propagates attempt-task cancellation to its HTTP operation.

### Webhook request routes

Enable `events/subscribe` and `events/unsubscribe` by supplying
`:webhooks` to `Events.extension/1`. Mark each event that supports this
delivery mode with `webhook: true` in its catalog callbacks. These events
include `"webhook"` in their advertised delivery modes.

```elixir
Events.extension(
  events: [
    {counter_descriptor, authorize: &MyEvents.authorize_counter/2, webhook: true}
  ],
  webhooks: [
    store: MyApp.WebhookStore,
    get_principal: &MyAuth.authenticated_principal/1,
    allowlist: [{principal, verified_url}],
    open: &MyEvents.open_webhook_source/3
  ]
)
```

The opener receives the admitted lease record, the normalized
`%{"cursor" => cursor, "maxAgeMs" => max_age_ms}` replay request, and the
request context. It starts a supervised `Worker` and attaches the source
before returning `{:ok, truncated?}`. The opener runs in a task with a
five-second timeout. The worker buffers occurrences until activation succeeds.
A subscribe result with a null cursor carries `"truncated" => false`.
Return an `Snodo.Error` in an `{:error, error}` tuple if startup fails. The
route discards the failed activation and closes an already attached worker. If a
refresh was rebuilding a stopped worker, a failed startup preserves the prior
grant until its original expiry, including its signing secrets. The store also
rolls back unfinished startup if the request process terminates. A retry can
rebuild the worker once the abandoned replacement has stopped. The source
owner monitors its worker and releases source resources when the worker stops.

The store rejects route mutations queued for five seconds or longer.
Same-subscription operations have a ten-second timeout for lease mutation,
including time spent waiting for another operation. If the store commits a
mutation as the route times out, the route returns the committed result
while that store instance is still running.
Unsubscribe then allows up to five seconds for the removed worker to stop.

Subscribe validates event visibility, argument schema and headers,
authorization, and callback consent. A live refresh renews the lease
and returns the worker's safe cursor. The API that creates a lease also
manages its refreshes. Unsubscribe uses the authenticated principal and exact
subscription key, waits for worker shutdown, and returns an empty result. The owner can remove a lease after losing event
visibility. The route still checks argument mirrors for a known event.

Applications that remove a webhook event name can call
`SubscriptionStore.set_event_admission(store, name, :closed)`. After it
returns `:ok`, update the catalog and arrange shutdown of existing
subscriptions. The store returns `{:error, :event_closed}` for new grants,
activation commits, and refreshes while admission is closed. The webhook
routes report this as `NotFound` with `data.kind: "event"`. Route callers
still authenticate and authorize through their normal request context.
Call with `:open` when the event can accept grants again. Names start open
after a store restart. Call the setter on the store's node. A remote call,
an unavailable store, or an update timeout returns `{:error, :store_unavailable}`.
The store bounds closed
names separately from live leases using its `:limit` option and returns
`{:error, :event_admission_limit}` when that bound is reached.

To notify a webhook receiver after removing an event type, close its
admission and remove the catalog entry, then call
`Delivery.retire_event(store, key, options)` for each affected subscription on
the store's node. Pass a lease record to target a specific generation. Keep
admission closed until these calls return. If your application sends deliveries
directly, pause new attempts and drain or cancel in-flight sends first. A source
opener that has passed its admission check can overlap retirement. If the lease
ends before the worker attaches, attachment fails and the opener is responsible
for cleaning up any resources it allocated.
Retirement ends the lease before sending a signed `terminated` notice with
`NotFound` and `data.kind: "event"`. Use an authorizer that checks whether
the principal and callback may receive the termination notice. The operation
waits for worker shutdown and reports the initial notice attempt. A provisional
rebuild uses the prior committed grant while it is live. Retiring a pending
lease without a live committed grant returns `{:ok, :no_notice}`.

Retryable notice failures use delays of 5, 30, 120, and 300 seconds within
ten minutes of retirement. Every retry rechecks receiver consent and signs
the same message with a fresh timestamp. Committing a replacement lease
with the same key on the store stops the previous notice's retry task before
activating the replacement. A failed activation leaves the pending notice.
If cancellation interrupted a send before it returned, the unfinished retry
can run again with the same message ID and original deadline.
The store can process other leases while waiting for the retry task to
stop. A delay that would reach or exceed the original retry deadline
settles the notice. The sender must cancel queued HTTP work when the
retry task stops. The store checks the window before calling the sender
and stops tasks at expiry. The sender controls HTTP dispatch and applies
its own connection and response timeouts. Requests already sent may
still reach the receiver. The store tracks up to `:limit` retired notices
separately from live leases. At that limit, further retirements make only
the initial attempt.

Refreshing a live worker includes its `deliveryStatus`. The response reports
`active: true`, the UTC timestamp of the latest acknowledged delivery
(`lastDeliveryAt`), and the latest delivery failure category (`lastError`).
Both fields are null until the worker has results to report. A failure
streak adds an ISO 8601 `failedSince` timestamp. An acknowledged delivery
clears the streak. Each newly started worker starts with empty delivery
history. Callback redirects follow the retry schedule and leave delivery
status unchanged. The response reports the categories defined by
[SEP-3415](https://modelcontextprotocol.io/seps/3415-events-extension#webhook-delivery-status).

## SDK interoperability

The pinned TypeScript SDK 2.6.0 client checks polling and push, plus webhook
subscribe, signed delivery, refresh, and unsubscribe. The
[TypeScript acceptance checks](../../interop/official_client/README.md) also
exercise polling and push from Snodo against the TypeScript SDK server.

The pinned Python SDK 2.4.1 checks Events through its generic method and
notification APIs. The [Python interoperability checks](../../interop/official_python/README.md)
cover catalog discovery and polling in both directions. The Python client
also receives a server-initiated push termination and separately cancels a
live push request.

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
`-32024`. Invalid request arguments return `-32602`. An unconfigured delivery mode
returns `-32026`. The HTTP listener and Plug adapter default to 256 simultaneous subscriptions.
Stdio defaults to 32. At the configured limit, push requests
return `-32025` before opening the source. Each transport also bounds pending
source opens to its subscription limit plus one. After cancellation the
extension gives a pending open up to 30 seconds to return a handle for cleanup.

Streamable HTTP requires a matching `Mcp-Name` on poll, push, subscribe,
and unsubscribe requests and returns HTTP 400 with `-32020` when it is
missing or mismatched. For a visible event,
an `x-mcp-header` annotation in its `inputSchema` requires a matching
`Mcp-Param-*` header for the corresponding argument. Clients omit the header
for absent or null values and may omit it for integers outside JavaScript's
safe range. The event's schema still applies to the argument. A malformed
header or a missing or mismatched required mirror returns HTTP 400 with
`-32020`. Polls use JSON and push streams use SSE.
Stdio and direct requests use the arguments in the request body.
Polling uses string replay cursors by default. Live polling uses
application-owned leases.
