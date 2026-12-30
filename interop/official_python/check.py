"""Acceptance checks using the unmodified official Python MCP SDK."""

import asyncio
import base64
import json
import os
import signal
import socket
import sys
import time
from contextlib import AsyncExitStack, asynccontextmanager, redirect_stdout, suppress
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import TextIO

import anyio
import httpx2
import uvicorn
from mcp import Client, MCPError, Method, StdioServerParameters, types
from mcp.client import MCPMessage, SendNext
from mcp.client.extension import ClientExtension, NotificationBinding
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client
from mcp.server import Server
from mcp.server.stdio import stdio_server
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import ClientDisconnect
from starlette.responses import JSONResponse, Response


ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
ELIXIR = os.environ.get("SNODO_ELIXIR", "elixir")
ENV = {**os.environ, "ERL_FLAGS": os.environ.get("ERL_FLAGS", "+S 4:4")}
VERSIONS = ("2026-07-28", "2025-11-25", "2025-06-18")
TRANSPORTS = ("stdio", "http")
EVENTS_EXTENSION = "io.modelcontextprotocol/events"
EVENT_REGION = "Région 1"
EVENT_POLL_NAME = "santé.changed"
LIVE_EVENT_NAME = "live.changed"
RETIRING_EVENT_NAME = "retiring.changed"
SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
EVENTS_CLIENT_TIMEOUT = 15
PYTHON_EVENTS_REGION_HEADER = "Event-Region"
STDIO_BOOTSTRAP = """
import os, runpy, sys, threading, time
from pathlib import Path

fixture, deadline, outcome_file = sys.argv[1:]
outcome = Path(outcome_file)

def expire():
    try:
        outcome.write_text("deadline exceeded", encoding="utf-8")
    finally:
        os._exit(1)

watchdog = threading.Timer(max(0, float(deadline) - time.monotonic()), expire)
watchdog.daemon = True
watchdog.start()
sys.argv = [fixture, "--serve-events-stdio"]
try:
    runpy.run_path(fixture, run_name="__main__")
finally:
    watchdog.cancel()
    watchdog.join()
outcome.write_text("clean", encoding="utf-8")
"""


class EventCatalog(types.Result):
    events: list[dict]


class EventSubscriptionParams(types.RequestParams):
    name: str
    arguments: dict[str, str]
    cursor: str | None = None


class EventBatch(types.Result):
    cursor: str | None = None
    events: list[dict]
    hasMore: bool
    nextPollMs: int
    truncated: bool


class EventActive(types.NotificationParams):
    cursor: str | None
    truncated: bool
    heartbeatMs: int


class EventOccurrence(types.NotificationParams):
    name: str
    eventId: str
    timestamp: str
    data: dict[str, str]
    cursor: str


class EventTerminated(types.NotificationParams):
    error: types.ErrorData


class PushCancellation(types.Result):
    requestId: int | str


class PushNotifications(ClientExtension):
    identifier = EVENTS_EXTENSION

    def __init__(self):
        self.active: asyncio.Queue[EventActive] = asyncio.Queue()
        self.terminated: asyncio.Queue[EventTerminated] = asyncio.Queue()

    def notifications(self):
        return (
            NotificationBinding(
                method="notifications/events/active",
                params_type=EventActive,
                handler=self.active.put,
            ),
            NotificationBinding(
                method="notifications/events/terminated",
                params_type=EventTerminated,
                handler=self.terminated.put,
            ),
        )


EVENTS_LIST = Method("events/list", types.RequestParams, EventCatalog)
EVENTS_POLL = Method("events/poll", EventSubscriptionParams, EventBatch, name_param="name")
EVENTS_STREAM = Method("events/stream", EventSubscriptionParams, types.EmptyResult, name_param="name")
EVENTS_ACTIVE = Method("notifications/events/active", EventActive, None)
EVENTS_OCCURRENCE = Method("notifications/events/event", EventOccurrence, None)
PUSH_CANCELLED = Method("fixture/push-cancelled", types.RequestParams, PushCancellation)


class ObservePushRequests:
    """Pass SDK messages through an ordinary transport write stream."""

    def __init__(self, stream, request_ids):
        self.stream = stream
        self.request_ids = request_ids

    async def __aenter__(self):
        await self.stream.__aenter__()
        return self

    async def __aexit__(self, *exc):
        return await self.stream.__aexit__(*exc)

    async def aclose(self):
        await self.stream.aclose()

    async def send(self, item):
        if isinstance(item.message, types.JSONRPCRequest) and item.message.method == EVENTS_STREAM.name:
            self.request_ids.append(item.message.id)
        await self.stream.send(item)


class ObservePushReplies:
    """Record lifecycle and response order without changing SDK read context."""

    def __init__(self, stream, request_ids, timeline):
        self.stream = stream
        self.request_ids = request_ids
        self.timeline = timeline

    @property
    def last_context(self):
        return getattr(self.stream, "last_context", None)

    async def __aenter__(self):
        await self.stream.__aenter__()
        return self

    async def __aexit__(self, *exc):
        return await self.stream.__aexit__(*exc)

    async def aclose(self):
        await self.stream.aclose()

    def __aiter__(self):
        return self

    async def __anext__(self):
        return self.record(await self.stream.__anext__())

    async def receive(self):
        return self.record(await self.stream.receive())

    def record(self, item):
        if isinstance(item, Exception):
            return item
        message = item.message
        if isinstance(message, types.JSONRPCNotification) and message.method.startswith("notifications/events/"):
            meta = (message.params or {}).get("_meta", {})
            self.timeline.append((message.method, meta.get(SUBSCRIPTION_ID)))
        elif isinstance(message, types.JSONRPCResponse) and message.id in self.request_ids:
            self.timeline.append(("complete", message.id))
        elif isinstance(message, types.JSONRPCError) and message.id in self.request_ids:
            self.timeline.append(("error", message.id))
        return item


@asynccontextmanager
async def observe_push(transport, request_ids, timeline):
    async with transport as (read, write):
        yield ObservePushReplies(read, request_ids, timeline), ObservePushRequests(write, request_ids)


@asynccontextmanager
async def server(
    fixture: Path, transport: str, version: str | None = None, *extra: str, errlog: TextIO | None = None
):
    args = [str(fixture), f"--{transport}"]
    if version is not None:
        args.append(version)
    args.extend(extra)

    if transport == "stdio":
        params = StdioServerParameters(command=ELIXIR, args=args, cwd=ROOT, env=ENV)
        yield stdio_client(params, errlog=errlog if errlog is not None else sys.stderr)
        return

    process = await asyncio.create_subprocess_exec(
        ELIXIR,
        *args,
        cwd=ROOT,
        env=ENV,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=errlog if errlog is not None else asyncio.subprocess.PIPE,
    )

    async def diagnostics():
        if errlog is not None:
            return Path(errlog.name).read_text(encoding="utf-8", errors="replace")
        return (await process.stderr.read()).decode(errors="replace")

    try:
        line = await asyncio.wait_for(process.stdout.readline(), 15)
        if not line:
            raise AssertionError(f"HTTP fixture exited before readiness: {await diagnostics()}")
        url = json.loads(line)["url"]
        assert url.startswith("http://127.0.0.1:")
        yield url
    finally:
        process.stdin.close()
        try:
            await asyncio.wait_for(process.wait(), 5)
        except TimeoutError:
            process.kill()
            await process.wait()
            raise AssertionError("HTTP fixture failed to stop on stdin EOF")
        assert process.returncode == 0, await diagnostics()


def text_result(result):
    assert not result.is_error, result
    assert result.content[0].type == "text", result
    return result.content[0].text


async def baseline(transport: str, version: str):
    async with server(HERE / "fixture.exs", transport, version) as target:
        mode = "auto" if version == "2026-07-28" else "legacy"
        async with Client(target, mode=mode) as client:
            assert client.protocol_version == version
            assert client.server_info.name == "python-interop"
            tools = await client.list_tools()
            assert [item.name for item in tools.tools] == ["echo"]
            assert tools.tools[0].input_schema["type"] == "object"
            assert text_result(await client.call_tool("echo", {"text": "python-ok"})) == "python-ok"

            resources = await client.list_resources()
            assert [item.uri for item in resources.resources] == ["interop://greeting"]
            read = await client.read_resource("interop://greeting")
            assert read.contents[0].text == "hello from snodo"

            prompts = await client.list_prompts()
            assert [item.name for item in prompts.prompts] == ["greet"]
            prompt = await client.get_prompt("greet", {"name": "Python"})
            assert prompt.messages[0].content.text == "Hello, Python"

            return {"transport": transport, "version": version, "operations": 7}


async def answer_elicitation(_context, params):
    if params.mode == "url":
        assert params.url == "https://example.invalid/preferences"
        return types.ElicitResult(action="accept")
    field = params.requested_schema["required"][0]
    values = {"color": "blue", "style": "compact", "label": "fresh"}
    return types.ElicitResult(action="accept", content={field: values[field]})


async def mrtr(transport: str):
    async with server(HERE.parent / "official_client/mrtr_fixture.exs", transport) as target:
        async with Client(target, mode="auto", elicitation_callback=answer_elicitation) as client:
            assert client.protocol_version == "2026-07-28"
            result = await client.call_tool("preference_preview", {"subject": "python"})
            expected = {"color": "blue", "style": "compact", "status": "preview"}
            assert json.loads(text_result(result)) == expected

            resource = await client.read_resource("preview://preferences")
            assert json.loads(resource.contents[0].text) == expected
            prompt = await client.get_prompt("preference_prompt")
            assert json.loads(prompt.messages[0].content.text) == expected

            reset = await client.call_tool("reset_preview", {})
            assert json.loads(text_result(reset)) == {"status": "accept", "stateDiscarded": True}
            url = await client.call_tool("url_preview", {})
            assert json.loads(text_result(url)) == {"consent": "accept", "externalStatus": "pending"}
            return {"transport": transport, "mrtr": "tool/resource/prompt, state and URL"}


async def answer_session_elicitation(_context, params):
    assert params.requested_schema["required"] == ["name"]
    return types.ElicitResult(action="accept", content={"name": "Python"})


async def answer_sampling(_context, params):
    assert params.max_tokens == 20
    return types.CreateMessageResult(
        role="assistant",
        content=types.TextContent(type="text", text="sampled"),
        model="python-model",
        stop_reason="endTurn",
    )


async def sessions(transport: str, version: str):
    async with server(HERE / "fixture.exs", transport, version, "--sessions") as target:
        async with Client(
            target,
            mode="legacy",
            elicitation_callback=answer_session_elicitation,
            sampling_callback=answer_sampling,
        ) as client:
            assert client.protocol_version == version
            assert text_result(await client.call_tool("elicit", {})) == "Hello, Python"
            assert text_result(await client.call_tool("sample", {})) == "python-model: sampled"
            return {"transport": transport, "version": version, "server_requests": 2}


async def progress(transport: str):
    async with server(HERE.parent / "official_client/progress_fixture.exs", transport) as target:
        async with Client(target, mode="auto", elicitation_callback=answer_elicitation) as client:
            assert client.protocol_version == "2026-07-28"
            observations = []
            acknowledgements = []

            async def callback(value, total, message):
                observations.append((value, total, message))
                acknowledgements.append(
                    asyncio.create_task(
                        client.call_tool(
                            "progress_ack", {"operation": "python-progress", "value": int(value)}
                        )
                    )
                )

            result = await client.call_tool(
                "progress_preview",
                {"mode": "mrtr", "operation": "python-progress"},
                progress_callback=callback,
            )
            assert text_result(result) == "fresh"
            assert all(
                text_result(acknowledged) == "acknowledged"
                for acknowledged in await asyncio.gather(*acknowledgements)
            )
            assert observations == [
                (value, 100, f"Stage {value}") for value in (0, 50, 100, 0, 50, 100)
            ]
            return {"transport": transport, "progress_callbacks": len(observations)}


def mirror_event_region(request: httpx2.Request, body: dict):
    # The SDK mirrors the event name. Its custom request API leaves extension
    # argument mirrors to the application.
    if request.headers.get("mcp-method") in (EVENTS_POLL.name, EVENTS_STREAM.name):
        params = body["params"]
        name = params["name"]
        if name == LIVE_EVENT_NAME:
            assert params.get("cursor") is None
        name_header = name
        if name == EVENT_POLL_NAME:
            encoded_name = base64.b64encode(name.encode()).decode("ascii")
            name_header = f"=?base64?{encoded_name}?="
        assert request.headers["Mcp-Name"] == name_header
        region = params["arguments"]["region"]
        if not region.isascii():
            encoded = base64.b64encode(region.encode()).decode("ascii")
            region = f"=?base64?{encoded}?="
        request.headers["Mcp-Param-Region"] = region


async def omit_live_poll_cursor(message: MCPMessage, call_next: SendNext):
    result = await call_next(message)
    if (
        message.method == EVENTS_POLL.name
        and message.params["name"] == LIVE_EVENT_NAME
        and [event["eventId"] for event in result["events"]] == ["live-1"]
    ):
        # Model a peer that omits the field before the SDK validates EventBatch.
        assert result["cursor"] is None
        result = dict(result)
        del result["cursor"]
    return result


async def wait_for_event_close(log: Path, request_id):
    prefix = b"events fixture closed "
    try:
        async with asyncio.timeout(5):
            while True:
                for line in log.read_bytes().splitlines(keepends=True):
                    if line.startswith(prefix) and line.endswith(b"\n"):
                        close = json.loads(line.removeprefix(prefix))
                        if close["id"] == request_id:
                            return close["reason"]
                await asyncio.sleep(0.02)
    except TimeoutError:
        raise AssertionError(f"fixture did not close Events request {request_id!r}") from None


async def cancel_live_events(client: Client, push: PushNotifications, request_ids, log: Path, transport: str):
    request = EventSubscriptionParams(name="cursorless.changed", arguments={"region": "Idle cursorless region"})
    expected_reason = "cancelled" if transport == "stdio" else "disconnected"
    # The fixture admits one subscription. The second active notification
    # proves the first cancellation freed that slot while the client stayed open.
    for _ in range(2):
        task = asyncio.create_task(client.request(EVENTS_STREAM, request))
        try:
            active = await asyncio.wait_for(push.active.get(), 5)
            request_id = request_ids[-1]
            assert active.meta[SUBSCRIPTION_ID] == request_id
            assert request_id not in request_ids[:-1]
            assert not task.done()
        except TimeoutError:
            if task.done() and not task.cancelled():
                task.result()
            raise
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        assert task.cancelled()
        assert await wait_for_event_close(log, request_id) == expected_reason
    return expected_reason


@asynccontextmanager
async def events_server(transport: str):
    fixture = HERE.parent / "official_client/events_fixture.exs"
    with TemporaryDirectory() as directory:
        log = Path(directory) / "events.stderr"
        with log.open("w") as errlog:
            try:
                async with server(fixture, transport, errlog=errlog) as target:
                    yield target, log
            except BaseException:
                sys.stderr.write(log.read_text(encoding="utf-8", errors="replace"))
                raise


async def events(transport: str):
    push_response_types = {}
    cancellation_posts = []

    async def prepare_http_request(request: httpx2.Request):
        if request.method == "POST":
            body = json.loads(request.content)
            if body.get("method") == "notifications/cancelled":
                cancellation_posts.append(body)
            mirror_event_region(request, body)

    async def remember_push_response(response: httpx2.Response):
        request = response.request
        if request.headers.get("mcp-method") == EVENTS_STREAM.name:
            request_id = json.loads(request.content)["id"]
            push_response_types[request_id] = response.headers["content-type"].split(";", 1)[0]

    async with events_server(transport) as (target, log), AsyncExitStack() as stack:
        if transport == "http":
            http = await stack.enter_async_context(
                httpx2.AsyncClient(
                    event_hooks={"request": [prepare_http_request], "response": [remember_push_response]},
                    # An idle read timeout must not close the stream before the cancellation check fails.
                    timeout=httpx2.Timeout(5.0, read=30.0),
                    trust_env=False,
                )
            )
            target = streamable_http_client(target, http_client=http)

        push = PushNotifications()
        request_ids = []
        timeline = []
        middleware = [omit_live_poll_cursor] if transport == "http" else None
        async with Client(
            observe_push(target, request_ids, timeline),
            mode="auto",
            read_timeout_seconds=10,
            middleware=middleware,
            extensions=[push],
        ) as client:
            assert client.protocol_version == "2026-07-28"
            assert EVENTS_EXTENSION in client.server_capabilities.extensions
            catalog = await client.request(EVENTS_LIST, types.RequestParams())
            assert sorted((entry["name"], entry["delivery"]) for entry in catalog.events) == [
                ("counter.changed", ["push"]),
                ("cursorless.changed", ["push"]),
                (LIVE_EVENT_NAME, ["poll"]),
                (RETIRING_EVENT_NAME, ["push"]),
                (EVENT_POLL_NAME, ["poll"]),
            ]

            request = EventSubscriptionParams(name=EVENT_POLL_NAME, arguments={"region": EVENT_REGION})
            checkpoint = await client.request(EVENTS_POLL, request)
            assert checkpoint.cursor == "before" and checkpoint.events == []
            request.cursor = checkpoint.cursor
            batch = await client.request(EVENTS_POLL, request)
            assert batch.cursor == "after"
            (event,) = batch.events
            assert event["eventId"] == "polled"
            assert event["name"] == request.name
            assert event["data"] == {"region": EVENT_REGION}
            request = EventSubscriptionParams(name=LIVE_EVENT_NAME, arguments={"region": EVENT_REGION})
            pages = [([], False, 3_500), (["live-1"], True, 60_000), (["live-2"], False, 60_000)]
            for ids, more, interval in pages:
                live = await client.request(EVENTS_POLL, request)
                omitted = transport == "http" and ids == ["live-1"]
                assert ("cursor" not in live.model_fields_set) == omitted
                assert live.cursor is None and live.hasMore == more and not live.truncated
                request.cursor = live.cursor
                assert live.nextPollMs == interval
                assert [item["eventId"] for item in live.events] == ids
                for item in live.events:
                    assert item["name"] == request.name and item["data"] == {"region": EVENT_REGION}

            retiring_request = EventSubscriptionParams(
                name=RETIRING_EVENT_NAME, arguments={"region": EVENT_REGION}
            )
            completed = await client.request(EVENTS_STREAM, retiring_request)
            active, terminated = await asyncio.gather(
                asyncio.wait_for(push.active.get(), 5),
                asyncio.wait_for(push.terminated.get(), 5),
            )
            assert (active.cursor, active.truncated, active.heartbeatMs) == ("caught-up", False, 30_000)
            assert terminated.error.code == -32023
            assert terminated.error.data == {"kind": "event"}
            assert completed.result_type == "complete"
            (subscription_id,) = request_ids
            assert active.meta[SUBSCRIPTION_ID] == terminated.meta[SUBSCRIPTION_ID] == subscription_id
            assert completed.meta[SUBSCRIPTION_ID] == subscription_id
            refreshed = await client.request(EVENTS_LIST, types.RequestParams())
            assert refreshed.events == [
                entry for entry in catalog.events if entry["name"] != RETIRING_EVENT_NAME
            ]
            for method in (EVENTS_POLL, EVENTS_STREAM):
                try:
                    await client.request(method, retiring_request)
                except MCPError as error:
                    assert (error.code, error.data) == (-32023, {"kind": "event"}), (
                        method.name, error.error
                    )
                else:
                    raise AssertionError(f"{method.name} accepted a retired event name")

            assert len(request_ids) == 2
            if transport == "stdio":
                # Drain any lifecycle frame already written after the retry response.
                await client.request(EVENTS_LIST, types.RequestParams())
            else:
                assert push_response_types[request_ids[1]] == "application/json"
            assert timeline == [
                ("notifications/events/active", subscription_id),
                ("notifications/events/terminated", subscription_id),
                ("complete", subscription_id),
                ("error", request_ids[1]),
            ]
            # The final response can reach the client before the source releases its slot.
            await wait_for_event_close(log, subscription_id)
            cancel_reason = await cancel_live_events(client, push, request_ids, log, transport)
            # The HTTP writer processes cancellation notifications before later requests.
            await client.request(EVENTS_LIST, types.RequestParams())
            assert not cancellation_posts, f"unexpected cancellation POSTs: {cancellation_posts!r}"
            return {
                "transport": transport,
                "cursor": batch.cursor,
                "events": len(batch.events),
                "live_poll": ["live-1", "live-2"],
                "omitted_poll_cursor": transport == "http",
                "push_termination": terminated.error.code,
                "retired_admission_kind": terminated.error.data["kind"],
                "push_cancellation": cancel_reason,
            }


def python_events_server(*, push: bool, stdio: bool = False):
    peer = Server("python-events-interop", version="1.0.0")
    peer.extensions[EVENTS_EXTENSION] = {}
    event_consumed = asyncio.Event()
    cancelled_request = asyncio.get_running_loop().create_future()
    cancellation_notice = asyncio.get_running_loop().create_future() if stdio else None

    async def list_events(context, _params):
        assert context.protocol_version == "2026-07-28"
        return EventCatalog(
            events=[
                {
                    "name": EVENT_POLL_NAME,
                    "description": "Replay a recorded health update",
                    "delivery": ["poll", "push"] if push else ["poll"],
                    "inputSchema": {
                        "type": "object",
                        "properties": {"region": {"type": "string", "x-mcp-header": PYTHON_EVENTS_REGION_HEADER}},
                        "required": ["region"],
                    },
                    "payloadSchema": {
                        "type": "object",
                        "properties": {"region": {"type": "string"}},
                        "required": ["region"],
                    },
                }
            ]
        )

    async def poll_event(context, params):
        assert context.protocol_version == "2026-07-28"
        assert params.name == EVENT_POLL_NAME
        assert params.arguments == {"region": EVENT_REGION}
        if params.cursor is None:
            return EventBatch(cursor="before", events=[], hasMore=False, nextPollMs=30_000, truncated=False)
        if push and params.cursor == "after":
            event_consumed.set()
            return EventBatch(cursor="after", events=[], hasMore=False, nextPollMs=30_000, truncated=False)

        assert params.cursor == "before"
        return EventBatch(
            cursor="after",
            events=[
                {
                    "name": EVENT_POLL_NAME,
                    "eventId": "python-poll-1",
                    "timestamp": "2026-12-01T00:00:00Z",
                    "data": params.arguments,
                }
            ],
            hasMore=False,
            nextPollMs=30_000,
            truncated=False,
        )

    async def stream_event(context, params):
        assert context.protocol_version == "2026-07-28"
        assert context.request_id is not None
        assert params.name == EVENT_POLL_NAME
        assert params.arguments == {"region": EVENT_REGION}
        assert params.cursor in ("before", "after")
        meta = {SUBSCRIPTION_ID: context.request_id}
        active = EventActive.model_validate(
            {"cursor": params.cursor, "truncated": False, "heartbeatMs": 30_000, "_meta": meta}
        )

        if params.cursor == "after":
            try:
                await context.session.notify(EVENTS_ACTIVE, active)
                # Keep the request open until the client cancels it.
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                cancelled_request.set_result(context.request_id)
                raise

        await context.session.notify(EVENTS_ACTIVE, active)
        await context.session.notify(
            EVENTS_OCCURRENCE,
            EventOccurrence.model_validate(
                {
                    "name": params.name,
                    "eventId": "python-push-1",
                    "timestamp": "2026-12-01T00:00:00Z",
                    "data": params.arguments,
                    "cursor": "after",
                    "_meta": meta,
                }
            ),
        )
        # A poll at the delivered cursor proves the client saw the event
        # while this request was still open.
        await asyncio.wait_for(event_consumed.wait(), 5)
        return types.EmptyResult.model_validate({"resultType": "complete", "_meta": meta})

    async def push_cancelled(_context, _params):
        request_id = await asyncio.wait_for(asyncio.shield(cancelled_request), 5)
        if cancellation_notice is not None:
            notice_id = await asyncio.wait_for(asyncio.shield(cancellation_notice), 5)
            assert notice_id == request_id
        return PushCancellation(requestId=request_id)

    async def record_cancellation(_context, params):
        cancellation_notice.set_result(params.request_id)

    peer.add_method(EVENTS_LIST, list_events)
    peer.add_method(EVENTS_POLL, poll_event)
    if push:
        peer.add_method(EVENTS_STREAM, stream_event)
        peer.add_method(PUSH_CANCELLED, push_cancelled)
    if stdio:
        peer.add_notification_handler(
            "notifications/cancelled", types.CancelledNotificationParams, record_cancellation,
        )
    return peer


def check_push_completion(result, request_id):
    assert result["resultType"] == "complete", result
    assert result["_meta"][SUBSCRIPTION_ID] == request_id, result


class ObserveStdioOutput(anyio.AsyncFile[str]):
    def __init__(self, output: TextIO):
        super().__init__(output)
        self.push_id = None
        self.push_completed = False

    async def write(self, line: str) -> int:
        message = json.loads(line)
        if message.get("method") == EVENTS_ACTIVE.name:
            self.push_id = message["params"]["_meta"][SUBSCRIPTION_ID]
        elif "result" in message and self.push_id is not None and message.get("id") == self.push_id:
            check_push_completion(message["result"], self.push_id)
            self.push_completed = True
        return await super().write(line)


async def serve_python_events_stdio():
    peer = python_events_server(push=True, stdio=True)
    output = ObserveStdioOutput(sys.stdout)
    with redirect_stdout(sys.stderr):
        async with stdio_server(stdout=output) as (read, write):
            await peer.run(read, write, peer.create_initialization_options(), raise_exceptions=True)
    assert output.push_completed, "Python stdio peer did not send a verified push completion"


async def run_snodo_events_client(*args: str):
    process = await asyncio.create_subprocess_exec(
        ELIXIR,
        str(HERE / "events_client.exs"),
        *args,
        cwd=ROOT,
        env=ENV,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        start_new_session=os.name == "posix",
    )
    output = asyncio.create_task(process.communicate())
    try:
        stdout, stderr = await asyncio.wait_for(asyncio.shield(output), EVENTS_CLIENT_TIMEOUT)
    except BaseException:
        # The stdio peer inherits the pipes and can still hold them after Elixir exits.
        with suppress(ProcessLookupError):
            if os.name == "posix":
                os.killpg(process.pid, signal.SIGKILL)
            elif process.returncode is None:
                process.kill()
        with suppress(TimeoutError):
            await asyncio.wait_for(output, 5)
        raise
    assert process.returncode == 0, stderr.decode(errors="replace")
    return json.loads(stdout)


async def check_push_sse_completion(body, request_id, push_completed):
    data_lines = []
    remainder = b""
    async for chunk in body:
        *lines, remainder = (remainder + chunk).split(b"\n")
        for line in lines:
            line = line.removesuffix(b"\r")
            if line.startswith(b"data:"):
                data_lines.append(line[5:].removeprefix(b" "))
            elif not line and data_lines:
                message = json.loads(b"\n".join(data_lines))
                data_lines.clear()
                if "result" in message:
                    assert message.get("id") == request_id, message
                    check_push_completion(message["result"], request_id)
                    push_completed.set()
        yield chunk


async def check_events_http(request, call_next, *, sse, push_completed, unexpected_posts):
    # The SDK compares decoded Mcp-Name values. Check the wire encoding and
    # the Events argument mirror here.
    method = request.headers.get("Mcp-Method")
    if request.method == "POST":
        if method == "notifications/cancelled":
            unexpected_posts.append(method)
            return await call_next(request)
        try:
            body = await request.json()
        except ClientDisconnect:
            if sse:
                unexpected_posts.append("POST disconnected before its method could be checked")
            return Response(status_code=400)
        except ValueError:
            if sse:
                unexpected_posts.append("POST carried invalid JSON")
            return await call_next(request)
        if isinstance(body, dict) and body.get("method") == "notifications/cancelled":
            unexpected_posts.append(body["method"])
        if method not in (EVENTS_POLL.name, EVENTS_STREAM.name):
            return await call_next(request)
        try:
            message = types.JSONRPCRequest.model_validate(body)
            params = EventSubscriptionParams.model_validate(message.params)
        except ValueError:
            return await call_next(request)
        if message.method == method:
            mirrors = {
                "Mcp-Name": params.name,
                f"Mcp-Param-{PYTHON_EVENTS_REGION_HEADER}": params.arguments.get("region"),
            }
            for header, value in mirrors.items():
                if value is None:
                    expected = []
                elif value.isascii():
                    expected = [value]
                else:
                    encoded = base64.b64encode(value.encode()).decode("ascii")
                    expected = [f"=?base64?{encoded}?="]
                if request.headers.getlist(header) != expected:
                    return JSONResponse(
                        {
                            "jsonrpc": "2.0",
                            "id": message.id,
                            "error": {"code": -32_020, "message": f"{header} must mirror the request body"},
                        },
                        status_code=400,
                    )
            response = await call_next(request)
            content_type = response.headers["content-type"].split(";", 1)[0]
            if method == EVENTS_STREAM.name:
                assert content_type == "text/event-stream", content_type
                response.body_iterator = check_push_sse_completion(response.body_iterator, message.id, push_completed)
            elif not sse:
                assert content_type == "application/json", content_type
            return response
    return await call_next(request)


async def events_against_python(transport: str, *, sse: bool = False):
    if transport == "stdio":
        # OTP can put its stdio port in a separate session from Elixir.
        # Give that peer the same deadline before it imports the SDK.
        with TemporaryDirectory() as directory:
            marker = Path(directory) / "peer-outcome"
            deadline = str(time.monotonic() + EVENTS_CLIENT_TIMEOUT)
            report = await run_snodo_events_client(
                "--stdio", sys.executable, "-c", STDIO_BOOTSTRAP,
                str(Path(__file__).resolve()), deadline, str(marker),
            )
            outcome = marker.read_text(encoding="utf-8") if marker.is_file() else "no exit marker"
            assert outcome == "clean", f"Python stdio fixture did not exit cleanly: {outcome}"
            return report

    # Keep the JSON response lane for polling. The SDK puts request-scoped
    # notifications on the POST response only in SSE mode.
    app = python_events_server(push=sse).streamable_http_app(json_response=not sse, stateless_http=True)
    push_completed = asyncio.Event()
    unexpected_posts = []
    app.add_middleware(
        BaseHTTPMiddleware,
        dispatch=partial(check_events_http, sse=sse, push_completed=push_completed, unexpected_posts=unexpected_posts),
    )
    with socket.create_server(("127.0.0.1", 0)) as listener:
        url = f"http://127.0.0.1:{listener.getsockname()[1]}/mcp"
        web_server = uvicorn.Server(uvicorn.Config(app, log_level="warning", lifespan="on"))
        serving = asyncio.create_task(web_server.serve(sockets=[listener]))
        try:
            report = await run_snodo_events_client("--http-sse" if sse else "--http", url)
        finally:
            web_server.should_exit = True
            await asyncio.wait_for(serving, 5)
        lifespan = web_server.lifespan
        assert lifespan.shutdown_event.is_set() and not (lifespan.shutdown_failed or lifespan.error_occurred), (
            "Python HTTP fixture did not shut down cleanly"
        )
        if sse:
            assert push_completed.is_set(), "Python HTTP peer did not send a verified push completion"
            assert not unexpected_posts, f"unexpected HTTP POSTs: {unexpected_posts}"
        return report


async def main():
    baseline_checks = [
        await baseline(transport, version)
        for transport in TRANSPORTS
        for version in VERSIONS
    ]
    mrtr_checks = [await mrtr(transport) for transport in TRANSPORTS]
    progress_checks = [await progress(transport) for transport in TRANSPORTS]
    session_checks = [
        await sessions(transport, version)
        for transport in TRANSPORTS
        for version in ("2025-11-25", "2025-06-18")
    ]
    event_checks = [await events(transport) for transport in TRANSPORTS]
    events_server_checks = [await events_against_python(transport) for transport in TRANSPORTS]
    events_server_checks.append(await events_against_python("http", sse=True))
    print(
        json.dumps(
            {
                "baseline": baseline_checks,
                "mrtr": mrtr_checks,
                "progress": progress_checks,
                "sessions": session_checks,
                "events": event_checks,
                "events_server": events_server_checks,
            }
        )
    )


if __name__ == "__main__":
    if sys.argv[1:] == ["--serve-events-stdio"]:
        asyncio.run(serve_python_events_stdio())
    else:
        asyncio.run(main())
