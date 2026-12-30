# Official Python SDK interoperability

These checks use the unmodified official `mcp` Python SDK with Snodo's
public client and server APIs. `pyproject.toml` pins the SDK and `uv.lock` pins its
dependencies. Python 3.13 and uv 0.12.21 are required.

From the repository root:

```sh
MIX_ENV=dev mix compile --warnings-as-errors
(cd extensions/events && MIX_ENV=dev mix compile --warnings-as-errors)
cd interop/official_python
uv sync --frozen
uv run --frozen python check.py
```

The baseline checks exercise the Python client over stdio and native Streamable
HTTP. Each transport runs against 2026-07-28, 2025-11-25, and 2025-06-18,
checking version negotiation or discovery, tool listing and calls, resource
listing and reads, and prompt listing and retrieval. A separate modern-protocol
check covers automatic MRTR retries with form and URL elicitation for tools,
resources, and prompts. The progress check verifies callbacks across an MRTR
retry on each transport. The session checks start the fixture with
`--sessions` and run 2025-11-25 and 2025-06-18 on each transport: the client's
elicitation and sampling callbacks answer the requests the server sends during
a tool call.

The Events check uses the SDK's generic `Method` API to list events, replay
from a saved cursor, and drain two live event pages with a null cursor on
both transports. It shares the server fixture with the TypeScript checks.
The HTTP lane uses SDK middleware to remove the cursor from the first live event page
before the caller's result model validates it. The client reads both events
and polls again without a replay cursor. The same fixture retires a live
push type. Python extension notification bindings receive the activation
and termination, and the generic request returns the final `complete`
result with the same subscription ID. A fresh catalog read omits the retired
type, and new poll and push requests report `NotFound` with `kind: "event"`.
[Python notification bindings][python-notifications]

Cancelling a live push request closes the source with `cancelled` on stdio
and `disconnected` on Streamable HTTP. The HTTP check also verifies that
no cancellation notification is posted. A second push request uses the freed
subscription slot on the same client.

The SDK emits `Mcp-Name` from `name_param` and the test
adds the fixture's Unicode `Mcp-Param-Region` mirror through the HTTP client's
request hook. The TypeScript SDK's Events extension derives that mirror from
the event descriptor. [Python method API][python-method] · [TypeScript Events API][ts-events]

The Snodo HTTP fixtures bind to loopback on an ephemeral port and stop on
stdin EOF. The checks do not visit elicitation URLs or call public services. A passing
result prints a JSON summary. CI runs the same command and uploads its output
even on failure.

The `events_server` check uses `Snodo.Client` with a Python SDK server over
stdio and loopback Streamable HTTP on 2026-07-28. The server advertises Events
and registers `events/list` and `events/poll` through `Server.add_method()`.
Snodo discovers the catalog, polls from the current position, and uses the
returned cursor to replay a Unicode-named event. On HTTP the SDK checks
`Mcp-Name` and the fixture checks the catalog's Unicode region argument
mirror.

The stdio and HTTP SSE lanes also register `events/stream`. The server uses
`ServerSession.notify()` to send activation and a Unicode event on the
originating request. Snodo polls at the delivered cursor while the stream
is open, then the server returns a complete result with the subscription ID.
The fixture verifies that final result and checks the reply content types
for SSE and for the separate HTTP JSON polling lane.
[Python server method registration][python-server-method] · [Python request-scoped notifications][python-server-notify]

Snodo then opens another push stream at the delivered cursor and closes it
while the Python handler is waiting. A fixture request on the same client
confirms that the handler stopped with the matching request ID. On stdio the
SDK also observes `notifications/cancelled` with that ID. On HTTP the
response disconnect stops the handler, and the fixture expects zero
cancellation POSTs.
[Python HTTP disconnect handling][python-http-disconnect]

`SNODO_ELIXIR` selects the Elixir executable. `SNODO_EBIN` overrides the default
`_build/dev/lib/snodo/ebin` directory.

[python-method]: https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/src/mcp/_method.py
[python-notifications]: https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/src/mcp/client/extension.py
[python-server-method]: https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/src/mcp/server/lowlevel/server.py#L586-L605
[python-server-notify]: https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/src/mcp/server/session.py#L153-L157
[python-http-disconnect]: https://github.com/modelcontextprotocol/python-sdk/blob/v2.4.1/src/mcp/server/_streamable_http_modern.py#L502-L525
[ts-events]: https://github.com/modelcontextprotocol/typescript-sdk/tree/v2.6.0/packages/client/src/ext/events
