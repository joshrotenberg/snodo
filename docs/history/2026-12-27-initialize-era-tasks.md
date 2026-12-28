# Initialize-era Tasks compatibility, 2026-12-27

[#399](https://github.com/joshrotenberg/snodo/issues/399) tracks the
experimental Tasks wire format from MCP 2025-11-25. Initialize-era sessions
shipped under [#401](https://github.com/joshrotenberg/snodo/issues/401).
Snodo's current Tasks package serves the 2026-07-28 extension.
[2025-11-25 Tasks specification](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/tasks)

## SDK evidence

The probes used the unmodified TypeScript client 2.6.0 and Python client
2.4.1 from Snodo's pinned interop environments. Each used legacy mode over
stdio against a local fixture that answered with the 2025-11-25 wire shapes.
The fixture advertised `tasks.requests.tools.call` and described an
optional task-capable tool. [Tower-mcp SDK matrix](https://github.com/joshrotenberg/tower-mcp/pull/1799)

| Probe | Observed result |
| --- | --- |
| TypeScript `Client.request` with explicit response schemas | Read the advertised capability and tool policy. Accepted the nested `tools/call` handle, then read status, retrieved the tool result, and cancelled using the legacy request shapes. |
| TypeScript `TasksClientExtension.get` | Rejected the legacy status. Its detailed snapshot expects the modern `ttlMs` and completed `result` fields. |
| Python `Client.request` with explicit method descriptors | Preserved the advertised capability and tool policy. Sent the augmented call, then rejected the nested handle in the standard `CallToolResult` validator because it lacked `content`. With the fixture's ID supplied directly, status, result, and cancellation succeeded. |

[TypeScript Tasks extension](https://github.com/modelcontextprotocol/typescript-sdk/tree/v2.6.0/packages/client/src/ext/tasks)
[Python client result validation](https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/src/mcp/client/session.py)

On Snodo at [`d44ad20`](https://github.com/joshrotenberg/snodo/commit/d44ad20ecbf628dee7416874c2ae05383de73433),
both SDKs initialized at 2025-11-25 and called an ordinary tool with and
without stdio sessions. They observed no Tasks capability or tool policy,
`-32602` for `tools/call` with `params.task`, and `-32601` for
`tasks/get`. On one mixed-version HTTP runtime, TypeScript's modern
Tasks helper completed a job. The legacy client established a real
session and got `-32601` when it sent `tasks/get` for that same ID.
Installing today's Tasks package on a legacy-only runtime raised
`extension targets unavailable protocol 2026-07-28`.
[Legacy request admission](../../lib/snodo/protocol/legacy.ex)
[Extension route registration](../../lib/snodo/extension/registry.ex)

The pinned conformance runner 0.2.0 lists ten extension-only Tasks server
scenarios. Its 2025-11-25 server and client lists have no Tasks entries.
[2025-11-25 frozen requirement set](../../conformance/requirements/2025-11-25.yaml)

## First server increment

Install a separate, opt-in adapter from `snodo_tasks` on the exact
2025-11-25 profile. Start with task-augmented tool calls, `tasks/get` and
`tasks/result` over session-backed stdio and HTTP. Project
`capabilities.tasks.requests.tools.call` in `initialize` and
`execution.taskSupport` in `tools/list` for the supported tools.

Give the adapter one internal activation rule shared by legacy route
admission, tool middleware and tool-result validation. For the selected
version, an installed adapter with its standard Tasks capability enabled
admits the owned routes and the supported tool augmentation. A client
that sends only standard capabilities can use these routes.
Keep the legacy capability and wire names in the adapter. Reuse the
ordinary router checks for the wrapped tool call.
[Extension registration and admission](../../lib/snodo/extension/registry.ex)
[Tasks dispatch and admission](../../extensions/tasks/lib/snodo/extensions/tasks.ex)

Use one runner, store and task ID across revisions. Map the legacy
`params.task.ttl` hint into the task's timing policy. Project a nested
creation handle and the legacy `ttl` and `pollInterval` fields from
the stored task. Apply the same caller-scope authorization to status
and result retrieval. [Tasks store contract](../../extensions/tasks/lib/snodo/extensions/tasks/store.ex)

Validate the tool outcome under its originating dialect, then store
successes from either creation path in the existing 2026-07-28 complete
tool-result shape. Store protocol errors in the task's error field. The
modern detailed snapshot embeds the stored result. The legacy `tasks/result`
projection removes the complete-result discriminator and the modern
server-info stamp, preserves the tool payload and application metadata,
and adds related-task metadata for the requested ID. Existing compatible
snapshots use the same projection. [Task shape functions](../../extensions/tasks/lib/snodo/extensions/tasks/task.ex)
[Modern tool-result shaping](../../lib/snodo/protocol/v2026_07_28.ex)

For a pending `tasks/result`, use the existing transport request deadline and
cancellation token to bound the wait. The transport defaults to 30 seconds
including queue time and reports execution timeout as `-32603`. Expiry or
cancellation of the result request ends its waiter. An explicit task
cancellation is a separate operation. Start with tools that can finish
without task-time input. Listing, task cancellation, and status
notifications are follow-on work.
[Request executor and timeouts](../../guides/transports.md#executor)
[Legacy result retrieval](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/tasks#result-retrieval)

## Acceptance for the adapter

- Exercise literal 2025-11-25 initialization, tool listing, task creation,
  status and result in `test/compliance/`. Use a client that sends only
  standard capabilities. Include ordinary synchronous calls, refusal of
  an undeclared tool, timeouts and cancellation of a result waiter, and
  access denial for another caller's task.
- Read completed tasks created through each revision from the other one
  using the same authorized scope. Assert each exact tool result,
  including a pre-adapter snapshot and its legacy metadata projection.
- Use TypeScript's legacy raw request path as SDK wire evidence. Keep the
  Python creation-result limitation visible in the matrix until a pinned
  SDK accepts the nested handle.
