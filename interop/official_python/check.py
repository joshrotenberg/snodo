"""Acceptance checks using the unmodified official Python MCP client."""

import asyncio
import base64
import json
import os
from contextlib import AsyncExitStack, asynccontextmanager
from pathlib import Path

import httpx2
from mcp import Client, Method, StdioServerParameters, types
from mcp.client import MCPMessage, SendNext
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client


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


class EventCatalog(types.Result):
    events: list[dict]


class EventPollParams(types.RequestParams):
    name: str
    arguments: dict[str, str]
    cursor: str | None = None


class EventBatch(types.Result):
    cursor: str | None = None
    events: list[dict]
    hasMore: bool
    nextPollMs: int
    truncated: bool


EVENTS_LIST = Method("events/list", types.RequestParams, EventCatalog)
EVENTS_POLL = Method("events/poll", EventPollParams, EventBatch, name_param="name")


@asynccontextmanager
async def server(fixture: Path, transport: str, version: str | None = None, *extra: str):
    args = [str(fixture), f"--{transport}"]
    if version is not None:
        args.append(version)
    args.extend(extra)

    if transport == "stdio":
        yield stdio_client(StdioServerParameters(command=ELIXIR, args=args, cwd=ROOT, env=ENV))
        return

    process = await asyncio.create_subprocess_exec(
        ELIXIR,
        *args,
        cwd=ROOT,
        env=ENV,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        line = await asyncio.wait_for(process.stdout.readline(), 15)
        if not line:
            raise AssertionError(f"HTTP fixture exited before readiness: {await process.stderr.read()}")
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
        diagnostics = (await process.stderr.read()).decode()
        assert process.returncode == 0, diagnostics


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


async def mirror_event_region(request: httpx2.Request):
    # The SDK mirrors the event name. Its custom request API leaves extension
    # argument mirrors to the application.
    if request.headers.get("mcp-method") == EVENTS_POLL.name:
        params = json.loads(request.content)["params"]
        name = params["name"]
        if name == LIVE_EVENT_NAME:
            assert params.get("cursor") is None
        name_header = name
        if name == EVENT_POLL_NAME:
            encoded_name = base64.b64encode(name.encode()).decode("ascii")
            name_header = f"=?base64?{encoded_name}?="
        assert request.headers["Mcp-Name"] == name_header
        encoded = base64.b64encode(EVENT_REGION.encode()).decode("ascii")
        request.headers["Mcp-Param-Region"] = f"=?base64?{encoded}?="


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


async def events(transport: str):
    fixture = HERE.parent / "official_client/events_fixture.exs"
    async with server(fixture, transport) as target, AsyncExitStack() as stack:
        if transport == "http":
            http = await stack.enter_async_context(
                httpx2.AsyncClient(event_hooks={"request": [mirror_event_region]}, trust_env=False)
            )
            target = streamable_http_client(target, http_client=http)

        middleware = [omit_live_poll_cursor] if transport == "http" else None
        async with Client(target, mode="auto", read_timeout_seconds=10, middleware=middleware) as client:
            assert client.protocol_version == "2026-07-28"
            assert EVENTS_EXTENSION in client.server_capabilities.extensions
            catalog = await client.request(EVENTS_LIST, types.RequestParams())
            assert sorted((entry["name"], entry["delivery"]) for entry in catalog.events) == [
                ("counter.changed", ["push"]),
                ("cursorless.changed", ["push"]),
                (LIVE_EVENT_NAME, ["poll"]),
                ("retiring.changed", ["push"]),
                (EVENT_POLL_NAME, ["poll"]),
            ]

            request = EventPollParams(name=EVENT_POLL_NAME, arguments={"region": EVENT_REGION})
            checkpoint = await client.request(EVENTS_POLL, request)
            assert checkpoint.cursor == "before" and checkpoint.events == []
            request.cursor = checkpoint.cursor
            batch = await client.request(EVENTS_POLL, request)
            assert batch.cursor == "after"
            (event,) = batch.events
            assert event["eventId"] == "polled"
            assert event["name"] == request.name
            assert event["data"] == {"region": EVENT_REGION}
            request = EventPollParams(name=LIVE_EVENT_NAME, arguments={"region": EVENT_REGION})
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

            return {
                "transport": transport,
                "cursor": batch.cursor,
                "events": len(batch.events),
                "live_poll": ["live-1", "live-2"],
                "omitted_poll_cursor": transport == "http",
            }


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
    print(
        json.dumps(
            {
                "baseline": baseline_checks,
                "mrtr": mrtr_checks,
                "progress": progress_checks,
                "sessions": session_checks,
                "events": event_checks,
            }
        )
    )


if __name__ == "__main__":
    asyncio.run(main())
