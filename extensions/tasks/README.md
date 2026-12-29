# Tasks extension

<!-- x-release-please-start-version -->
This independent `:snodo_tasks` Mix package implements the released SEP-2663
Tasks extension for MCP `2026-07-28` without adding task methods or capabilities
to the core protocol catalog. Its only runtime dependency is the `snodo` core;
the core does not compile or depend on Tasks. Add it with
`{:snodo_tasks, "~> 0.5.0"}`, or with one of the durable stores, which bring it
with them.
<!-- x-release-please-end -->

Tasks is a Beta MCP extension. See
[Extension maturity](https://hexdocs.pm/snodo/extensions.html#extension-maturity)
for compatibility expectations.

The package owns its source, tests, contract evidence, formatting, Credo, and
Dialyzer gates. From this directory, run:

```sh
mix quality
mix quality.types
mix tasks.contract
mix examples
mix tasks.stress
```

The package maintains 10 local contract groups. The root
`mix quality`, `mix quality.types`, and `mix examples` commands delegate to the
child package where appropriate.

`mix tasks.stress` is a separately invoked, deterministic correctness workload
for many-writer compare-and-set contention, lease fencing, and repeated Runner
batches. It produces exact invariant results plus descriptive timings, and
accepts `--json` for artifact collection. The harness takes any store; in
this repository the PostgreSQL and SQLite packages run it with
`mix tasks.postgres.stress` and `mix tasks.sqlite.stress`. See
[`stress-testing.md`](https://github.com/joshrotenberg/snodo/blob/main/extensions/tasks/stress-testing.md).

To implement another backend, see the [custom store guide](guides/custom-stores.md).

The frozen Tasks conformance fixture combines core and extension tools. Start
it from the `conformance/fixture` Mix project at the repository root, which has
the core, Tasks, and the Plug adapter on its code path:

```sh
cd conformance/fixture
MCP_PORT=3001 mix run ../fixture_server.exs
```

## What is implemented

- bilateral `io.modelcontextprotocol/tasks` capability negotiation with empty
  settings;
- server-directed task creation around selected `tools/call` operations;
- application policy per tool: `:sync`, `:optional`, or `:required`;
- flat `CreateTaskResult` and `DetailedTask` wire shapes;
- `tasks/get`, `tasks/update`, and `tasks/cancel`;
- application-owned store and independently supervised runner boundaries;
- versioned, JSON-safe `Work` descriptors persisted atomically with each Task;
- application-owned `WorkExecutor` resolution on initial and recovery claims;
- immutable exact-delay retry policies persisted with work descriptors;
- explicit executor-requested retry, restart-safe backoff, and atomic
  retry-exhaustion failure;
- versioned, validated, JSON-safe state-transition events;
- revisioned compare-and-set transitions, duplicate event-ID idempotency, and
  atomic terminal-state races;
- action-scoped opaque request access plus renewable, generation-fenced worker
  claims with exact-task leases;
- exact-task claiming, claim-next recovery, renewal, release, and
  creation-based TTL reaping through the generic store contract;
- mid-task input parking, partial fulfillment, and lifetime-unique input keys;
- store-authoritative input acceptance with a persisted accepted-response inbox
  and deterministic recovery replay;
- a detached execution context that drops request-only transport authority,
  identifiers, metadata, and cancellation state before work starts;
- both volatile `Store.Memory` and local durable `Store.Dets` adapters;
- Streamable HTTP `Mcp-Name` admission mirrored from `params.taskId`;
- tool-domain errors as completed `isError` results and protocol failures as
  failed Tasks;
- limits on concurrent workers, stored and active Tasks, worker runtime, work
  input size, and `taskId` lengths, described under [Limits](#limits);
- client helpers on `Snodo.Client`, described under [Client](#client).

On 2026-07-28, `tasks/list` and `tasks/result` return method-not-found.

### Tasks over 2025-11-25

Install `{Snodo.Extensions.Tasks.Legacy, store: store_ref}` on a runtime
that enables 2025-11-25, and give its transport `sessions: true`. Use the
same store reference as the modern Tasks extension or supply an existing
store. With only a store configured, the legacy session advertises
`"tasks": {}` during initialization and serves `tasks/get` and
`tasks/result` for callers authorized by the store's scope policy. Array
and scalar structured results keep their JSON text content on this dialect.

To accept task-augmented calls from legacy clients, add `:runner` and a
list of optional task-capable names to the adapter's options.

```elixir
{Snodo.Extensions.Tasks.Legacy,
 store: store_ref, runner: MyApp.TaskRunner, task_tools: ["slow_job"]}
```

The session advertises `tasks.requests.tools.call` in this configuration.
Those names advertise optional support in `tools/list`, so a call with
ordinary arguments still runs synchronously. A call with `params.task`
returns a nested task handle. A positive `task.ttl` hint can shorten the
configured `:ttl_ms` (default 3,600,000 ms). The resulting expiration must
fit the supported timestamp range. Invalid hints return -32602. Use tools
that can finish without requesting input during the task.

Set `cancel: true` (default `false`) on the adapter to advertise
`tasks.cancel`, even with an empty `:task_tools` list. Supply the adapter
with a `:runner` from the same Snodo Tasks version. An authorized
`tasks/cancel` commits the cancellation, asks the runner to stop the
worker, and returns the legacy task status. A terminal, unknown, or
inaccessible task ID returns -32602.

With `Store.Memory`, `Store.Dets`, `Store.SQLite`, or `Store.Postgres`, enable
`list: true` (default `false`) to advertise `tasks.list`. The adapter returns
live tasks the caller's scope can read. `:list_page_size` defaults to 100 and accepts 1
through 100. Follow `nextCursor` until it is absent. New tasks follow insertion
order. Entries already present during an in-process upgrade are
ordered by creation timestamp and ID when the index is first built.
DETS also rebuilds that order from durable records when reopened. A cursor
from an earlier store process expires on reopen.
Tasks added during traversal may appear on later pages. A cursor
expires if its last returned task expires or is removed. Invalid or stale
cursors, including cursors longer than 2,048 bytes, return -32602. With
`scope: :shared`, all clients can enumerate the tasks in the shared scope.
SQLite and PostgreSQL require separate V3 migrations before enabling listing.
The [SQLite adapter](https://github.com/joshrotenberg/snodo/blob/main/extensions/tasks_sqlite/README.md#authorization-scope)
and [PostgreSQL adapter](https://github.com/joshrotenberg/snodo/blob/main/extensions/tasks_postgres/README.md#authorization-scope)
document their page order and cursor lifetimes.

Set `status_notifications: true` on the legacy adapter and configure the
runtime's `:subscription_source` to deliver task status events. With a
`Snodo.Subscription.Hub` source, the runner publishes committed status changes
to the session that started the task-augmented call during its initial local
execution. The runner rechecks the authorized revision before publishing.
Delivery is best effort. A status can be skipped when read authorization
or publication takes more than 1,000 ms, a newer revision is visible, or the
publication queue is full. A task may transition again while a notification is in
transit. Use `tasks/get` for its current status.

Applications can publish subsequent changes, including for recovered work,
using the originating session's request context. Capture that context
at the request boundary. Deferred tool handlers receive a detached context,
so publish from the application's session-aware code. For a Hub:

```elixir
with {:ok, event} <- Snodo.Extensions.Tasks.Legacy.status_event(context, task_id) do
  Snodo.Subscription.Hub.publish(hub, event)
end
```

The helper uses the same store authorization as `tasks/get`. The event is
addressed to that session only, including when another session can read the
same task. It carries `notifications/tasks/status` on the stdio connection or
the standalone HTTP GET stream. The option defaults to `false`. Clients can
continue polling task status with `tasks/get`.
For explicit runtime capabilities, include
`io.modelcontextprotocol/tasks-2025-11-25` in the `"extensions"` map.

A pending result is read from the store every 100 ms until the task settles
or the transport cancels the request. The transport's `:request_timeout`
defaults to 30 seconds and sends JSON-RPC -32603 on expiry. Cancelling the
request stops waiting and the task can continue independently.

## Application setup

The runtime never starts task infrastructure implicitly. Start and supervise a
store and runner in the application, then pass their references as extension
options.

Every store requires `:scope`. It is either a function that derives the
caller's authorization scope from the request context, or `:shared`, which
gives every principal one scope. A task in another scope is reported as unknown.
With `:shared`, anyone who holds a task ID can read, update, cancel, and
subscribe to that task, so use it only when every caller is the same principal.


```elixir
alias Snodo.Extensions.Tasks
alias Snodo.Extensions.Tasks.Runner
alias Snodo.Extensions.Tasks.Store.Memory

{:ok, store} =
  Memory.start_link(
    scope: fn context -> {context.auth[:tenant_id], context.auth[:subject]} end
  )

store_ref = {Memory, store}
{:ok, runner} =
  Runner.start_link(
    store: store_ref,
    instrumentation: {MyApp.MCPInstrumentation, []}
  )

runtime =
  Snodo.Server.Runtime.new(
    router: router,
    protocols: [Snodo.Protocol.V2026_07_28],
    extensions: [
      {Tasks,
       store: store_ref,
       runner: runner,
       task_support: %{
         "quick_report" => :optional,
         "durable_export" => :required
       }}
    ],
    server_info: %{"name" => "example", "version" => "0.1.0"}
  )
```

The optional instrumentation sink receives bounded job start/stop and timed
store-transition events. It never receives work input, access values, results,
errors, or input responses. The shared event catalog and a `:telemetry` bridge
are documented in [the instrumentation guide](https://hexdocs.pm/snodo/instrumentation.html).
The included stress harness consumes those same events to prove balanced job
lifecycle and runner drain behavior without making latency thresholds part of
correctness.

An optional tool runs synchronously when the request does not declare Tasks and
runs in the Tasks runner when it does. A required tool returns JSON-RPC
`-32021` without the per-request declaration.

Policy values may also be `{mode, task_options}` or an arity-2 function of
`(params, context)`. This lets an application choose sync/task execution per
invocation without putting policy on the wire.

## Durable work and recovery

Before a Task is created, the tool call passes the same lookup, authorization,
and argument checks as a direct call. A refused call, or one with invalid
arguments, gets the direct call's response and creates no Task, so an executor
only receives work that was authorized and validated.

Every Task is created with a `Snodo.Extensions.Tasks.Work` descriptor containing
an application-defined `type`, JSON-safe `input`, and stable
`idempotency_key`. A versioned immutable `RetryPolicy` is part of that
descriptor; its default is an empty delay list, so executor failures do not
retry unless the application opts in. The default descriptor records a
`tools/call` name and arguments. Within the Tasks integration, the builder's
idempotency key must equal the supplied Task ID so initial and recovered
attempts expose one dedupe identity. Applications that need durable
authorization or tenancy identity can supply an arity-4 `:work_builder`
extension option:

```elixir
work_builder = fn task_id, tool_name, arguments, context ->
  Snodo.Extensions.Tasks.Work.new(task_id, "my_app/tool-call", %{
    "tool" => tool_name,
    "arguments" => arguments,
    "principal" => %{
      "tenant" => context.auth[:tenant_id],
      "subject" => context.auth[:subject]
    }
  })
end
```

Pass that function as `work_builder: work_builder` beside `store`, `runner`, and
`task_support` in the `{Tasks, ...}` extension options shown above.

The builder is the application's explicit security boundary: project only the
stable identity required to resume work. Do not persist `Snodo.Context`, request
transport handles, bearer tokens, or the complete authentication structure.
The descriptor and initial Task snapshot are committed atomically before the
creation result is returned.

For restartable execution, configure a `{module, state}` `WorkExecutor` and
enable recovery on the independently supervised runner:

```elixir
alias Snodo.Extensions.Tasks.Runner
alias Snodo.Extensions.Tasks.Store.Dets

{:ok, store} =
  Dets.start_link(
    path: "/var/lib/my_app/mcp-tasks.dets",
    scope: fn context -> context.auth[:tenant_id] end
  )

store_ref = {Dets, store}

{:ok, runner} =
  Runner.start_link(
    store: store_ref,
    executor: {MyApp.TaskWorkExecutor, application_state},
    recover: true,
    lease_ms: 30_000,
    heartbeat_ms: 10_000,
    reap_interval_ms: 60_000
  )
```

The executor's runtime state is rebuilt by the application and is never stored
in the work descriptor. Its `execute/3` callback receives the descriptor, a
cooperative cancellation token, and the configured state, then returns the
runner's completed, failed, or explicit retry outcome. The runner claims work,
renews its lease while active, releases it after a graceful finish, and uses
`claim_next/3` to recover unclaimed or expired work. A reclaimed Task receives
a higher claim generation, so the prior worker can no longer commit lifecycle
events.
`Store.Dets` also advances a persisted boot epoch when reopened, immediately
fencing leases from the previous store process.

Configure exact retry timing either on a descriptor or through the extension's
global/per-tool `:retry_policy` option:

```elixir
alias Snodo.Extensions.Tasks.RetryPolicy
alias Snodo.Extensions.Tasks.Work

policy = RetryPolicy.new!([250, 1_000, 5_000])

work =
  Work.new!(task_id, "my_app/export", %{"exportId" => export_id},
    retry_policy: policy
  )
```

`RetryPolicy.fixed!/2` and `exponential!/3` are conveniences that expand to the
same exact persisted list. An executor requests the next entry explicitly:

```elixir
{:retry, json_rpc_error, "Export backend is temporarily unavailable"}
```

The `retry_requested` store transition uses `delays_ms[retry_count]`, anchors
`retry_at` to the store-assigned commit timestamp, and atomically increments
the private retry count. If no entry remains, that same transition fails the
Task with the executor's supplied error instead of creating a race between
scheduling and terminal settlement. During backoff the runner releases its
claim. Local timers improve responsiveness, while `claim/4`, `claim_next/3`,
and periodic recovery consult persisted `retry_at` using the store's clock, so
a runner restart cannot run work early or lose a scheduled retry.

Valid `{:failed, error, status_message}` outcomes remain terminal. Exceptions,
throws, exits, invalid executor returns, and cancellation do not implicitly
consume retry policy; they fail closed or follow the existing cancellation
and claim-recovery paths. A fallback closure cannot request retry without a
configured durable `WorkExecutor`, because there would be no restartable
execution boundary for the next claim.

Runner results and input calls are also bound to the exact local execution
attempt. A replacement removes the old job identity, rejects its execution
token, promptly terminates its supervised BEAM process, and only then installs
the recovered worker. A late result or input request therefore cannot borrow
the replacement generation's lease.

Those operations are adapter-neutral: `Store.claim/4`, `claim_next/3`,
`renew/3`, `release/2`, `worker_snapshot/3`, and `reap/1` define the same
contract for Memory, DETS, and the optional PostgreSQL and SQLite siblings.

Recovery is intentionally **at least once**, not exactly once. A worker may
perform an external side effect and fail before recording completion. Claim
generation prevents stale framework commits, but the application must use
`Work.idempotency_key` to deduplicate external effects and design its executor
for replay. The finite delay list bounds committed application-requested
retries. Ambiguous redelivery after a hard runner/node failure does not consume
that list, so physical executor invocations can still repeat under repeated
crashes; that distinction is inherent in the at-least-once model.

## Limits

Every limit has a default, so an application that sets none is still bounded.

| Option | Set on | Default | Over the limit |
|---|---|---|---|
| `:max_jobs` | `Runner` | 32 | creation refused, retryable |
| `:max_runtime_ms` | `Runner` | 3,600,000 (one hour) | worker stopped, Task fails |
| `:reap_interval_ms` | `Runner` | 60,000 | not a limit; `nil` turns off reaping |
| `:max_tasks` | each store | 10,000 | creation refused, retryable |
| `:max_active_tasks_per_scope` | each store | 100 | creation refused, retryable |
| `:max_work_input_bytes` | `{Tasks, ...}` options | 262,144 (256 KiB) | -32602 |

`:max_runtime_ms`, `:max_tasks`, `:max_active_tasks_per_scope`, and
`:max_work_input_bytes` also accept `:infinity`. A `taskId` is at most 256
bytes and one `subscriptions/listen` request takes at most 100 `taskIds`;
longer IDs or longer lists are refused with -32602.

A refused creation stores nothing and returns this JSON-RPC error, where
`limit` names the option that refused it:

```json
{"code": -32603, "message": "Task capacity exhausted",
 "data": {"retryable": true, "limit": "max_jobs"}}
```

The same request can succeed once running Tasks finish, or, for `:max_tasks`,
once expired Tasks are reaped.

Each count lives where it holds:

- `:max_jobs` counts the workers of one runner. Workers are processes in that
  BEAM and none survive a restart, so the runner's own job map is the count.
  `Runner.create_task/5` checks it, stores the Task, and starts it in one
  runner call. A due retry that finds the runner full waits for a free slot,
  and recovery claims no more work than the free slots.
- `:max_tasks` and `:max_active_tasks_per_scope` count stored Tasks, so they
  are options of each store and are checked inside `create/4`. They hold across
  runners, nodes, and restarts. Active means working or input-required;
  finished and expired Tasks count toward `:max_tasks` until they are reaped.
  With `scope: :shared` every principal has the same scope, so
  `:max_active_tasks_per_scope` bounds all active Tasks together.
  `Store.Memory` counts its map, `Store.Dets` keeps an index of active Tasks
  rebuilt from the table on every open, `Store.SQLite` counts inside its
  `IMMEDIATE` transaction, and `Store.Postgres` counts under a
  transaction-scoped advisory lock that serializes creation.
- `:max_runtime_ms` counts from the claim that started a worker and includes
  time spent waiting for input. A recovered or retried attempt starts a new
  count.

## Mid-task input

Ordinary MRTR and task-owned input are separate lifecycles. Complete ordinary
`Snodo.Result.input_required/1` exchanges synchronously before selecting task
execution; once inside a task, use `Tasks.await_input/3` and `tasks/update`.
Workers enforce the selected dialect's result admission and fail with a
protocol error if they return ordinary `input_required` or another task handle
as their final result. There is no automatic continuation bridge between the
two lifecycles. `await_input/3` remains a low-level lifecycle API: applications
must authorize the interaction and validate returned content before effects.

A tool executing inside a Task can suspend on an input request:

```elixir
request =
  Snodo.Elicitation.form("Confirm export", %{
    "type" => "object",
    "properties" => %{"confirmed" => %{"type" => "boolean"}},
    "required" => ["confirmed"]
  })

with {:ok, response} <- Tasks.await_input(context, "export-confirmation", request) do
  {:ok, Snodo.Result.structured(%{"confirmation" => response})}
end
```

The Task becomes `input_required`; a matching `tasks/update.inputResponses`
wakes the worker. Unknown or already-answered update keys are ignored. The
snapshot retains both the original request and its accepted response: after
recovery, repeating the same key and structurally identical request returns the
persisted response without another input event, while repeating an outstanding
request reattaches to it. Reusing the key with a different request is rejected.

## Lifecycle guarantees

```text
working -> input_required | completed | failed | cancelled
input_required -> working | completed | failed | cancelled
completed | failed | cancelled -> immutable
```

The Task snapshot and work descriptor are visible before the creation result is
returned. Completion and cancellation race through revisioned compare-and-set
events, and a late worker result cannot resurrect a cancelled Task. Retrying
the same event ID is idempotent and returns its original committed revision.
The runner is independent of the request-scoped executor, so work can outlive
the request that returned the task handle.

`Snodo.Context` crosses the store boundary only for `authorize/3`. The store
returns an opaque access value bound to one action; reads and request mutations
use that value rather than retaining the context. A runner separately acquires
an unguessable, renewable lease restricted to worker lifecycle events for that
exact Task and claim generation. The worker receives a detached context without
request transport handles, request ID, session, progress, original metadata,
or request cancellation authority.

Input responses are first accepted by the authoritative store transition. They
are persisted in the snapshot's private inbox before a local waiter is woken,
so acceptance is not inferred from runner-local state. Both included adapters
hide cross-scope access as not-found and implement the same revision,
event-replay, authority, claim, and reaping contract.

## Persistence and TTL policy

- `Store.Memory` is the fast volatile adapter. `Store.Dets` persists the full
  aggregate as versioned JSON binaries and syncs creation, transitions, claims,
  renewal, release, and reaping before acknowledging them.
- Adapter and runner calls wait for the authoritative reply instead of using
  the default five-second `GenServer.call/3` timeout, so a slow sync cannot
  report a timeout after silently committing a claim or mutation.
- `Store.Dets` is a local, single-node reference adapter, not a production
  distributed store. Its GenServer serializes operations in one BEAM, DETS has
  a 2 GB file limit, and it does not coordinate claims across nodes. The
  separate [`:snodo_tasks_postgres`](https://hexdocs.pm/snodo_tasks_postgres) package
  implements the same contract with an application-owned `Ecto.Repo`, row
  locks, database time, and fenced leases without adding Ecto to this package.
  The separate [`:snodo_tasks_sqlite`](https://hexdocs.pm/snodo_tasks_sqlite) package keeps
  the same Repo/migration ownership while providing file-backed, single-host
  durability through SQLite `IMMEDIATE` transactions and one serialized writer.
- `Store.reap/1` and the runner's `:reap_interval_ms` (default 60,000)
  implement this project’s cleanup policy: the whole aggregate becomes
  removable at `createdAt + ttlMs`, including if it is active, while
  `ttlMs: nil` is never automatically reaped. From that moment every store's
  `get/3` and request transitions treat the Task as unknown, so `tasks/get`,
  `tasks/update`, `tasks/cancel`, and `subscriptions/listen` report it as
  unknown before the reaper deletes it. The Tasks protocol permits a server to
  make an expired Task unavailable or delete it; it does not require every
  implementation to use this adapter's eager deletion policy.
- `Store.Memory` and `Store.Dets` reap every expired Task in one call. The SQL
  stores delete at most `:reap_batch_size` (default 500) per call, so with the
  default interval each runner removes at most 500 expired Tasks a minute.
  Raise `:reap_batch_size` or lower `:reap_interval_ms` to remove more.
- `Store.Dets` rewrites and syncs a Task's whole record, including its event
  history, on every claim, heartbeat renewal, release, and applied transition,
  and decodes every record on each recovery claim and reap.
- Retry/backoff remains at-least-once rather than exactly once. Applications
  own idempotent external effects and decide when their executor explicitly
  returns `{:retry, error, status_message}`.

## Client

`Snodo.Extensions.Tasks.Client` calls a Tasks server through any
`Snodo.Client`. It sends its requests with the client's public functions, so
the client's input handlers, timeouts, and transport apply.

```elixir
alias Snodo.Extensions.Tasks.Client, as: TasksClient

{:ok, client} =
  Snodo.Client.connect({:stdio, "my_server", []},
    input_handlers: %{form: &MyUI.form/1}
  )

{:ok, true} = TasksClient.server_supports?(client)

case TasksClient.call_tool(client, "durable_export", %{"id" => 7}) do
  {:task, status} -> TasksClient.await(client, status, timeout: 120_000)
  {:ok, result} -> {:ok, result}
  {:error, error} -> {:error, error}
end
```

- Each function declares the extension in its own request's client
  capabilities, so the client needs no extra configuration and its other
  calls are unaffected. `capabilities/1` builds a `:client_capabilities`
  value that declares it on every request instead.
- `call_tool/4` returns `{:task, status}` when the server created a task and
  the ordinary `Snodo.Client.call_tool/4` response when it ran the tool at
  once. `call_and_await/5` does both steps.
- `get/3`, `update/4`, and `cancel/3` send `tasks/get`, `tasks/update` with
  `inputResponses`, and `tasks/cancel`.
- `await/3` waits for a task to finish. It polls `tasks/get` at the task's
  `pollIntervalMs` (at least 50 ms), or with `listen: true` waits for
  `notifications/tasks` on a `subscriptions/listen` stream filtered by
  `taskIds`. The wait is bounded by `:timeout`, 60,000 ms by default: each
  request gets the time left as its timeout, and on a direct client, which
  has no request timeout, each `tasks/get` and `tasks/update` runs in a task
  stopped at the deadline. At the limit it returns -32001 with the last
  status in `cause`, and the task keeps running. On a direct client the wait
  for a `listen: true` stream's acknowledgement is not bounded, because the
  stream belongs to the calling process; the module doc lists what else the
  limit does not interrupt.
- An `input_required` task is answered with the client's `:input_handlers`
  (form and URL elicitation, sampling, roots), whose responses are checked as
  `Snodo.Client` checks them, with a function given as `:input`, or returned
  to the caller as `{:input_required, status}`.

Statuses decode into `Snodo.Extensions.Tasks.Client.Status`. A finished
task's outcome is `{:ok, result}` with the final `CallToolResult` map,
`{:error, %Snodo.Error{}}` with the task's JSON-RPC error, or
`{:cancelled, status}`.

Over Streamable HTTP, `tasks/get`, `tasks/update`, and `tasks/cancel` need an
`Mcp-Name` header mirrored from `params.taskId`. The client selects the Tasks
transport policy for those methods, so the HTTP transport sends the mirrored
header automatically. The task methods and `await/3` work over direct, stdio,
and HTTP clients.

## Remaining boundaries

- `taskIds` filters and `notifications/tasks` reuse core's application-owned
  subscription source, backpressure, cancellation, and transport lifecycle.
  Tasks validates peer negotiation, admits only store-visible IDs, exposes
  `Tasks.status_event/2`, and owns the final wire shape. Applications still
  decide how store or domain changes are published into their chosen source;
  the Runner does not impose a PubSub system.
- Authentication is not invented by the extension. A transport/application
  supplies `context.auth`; `authorize/3` derives application-specific opaque
  access and the store enforces it on later operations.
- The framework signals the execution token, promptly terminates the supervised
  worker process, and protects Task state atomically. Spawned or external side
  effects remain cooperatively cancellable application work.

See the focused tests under `test/tasks_*` and the executable memory, durable
recovery, retry, subscription, and client walkthroughs:

- [`07_tasks_memory.exs`](https://github.com/joshrotenberg/snodo/blob/main/examples/07_tasks_memory.exs)
- [`08_tasks_durable.exs`](https://github.com/joshrotenberg/snodo/blob/main/examples/08_tasks_durable.exs)
- [`09_tasks_retry.exs`](https://github.com/joshrotenberg/snodo/blob/main/examples/09_tasks_retry.exs)
- [`17_tasks_subscriptions.exs`](https://github.com/joshrotenberg/snodo/blob/main/examples/17_tasks_subscriptions.exs)
- [`26_tasks_client.exs`](https://github.com/joshrotenberg/snodo/blob/main/examples/26_tasks_client.exs)
