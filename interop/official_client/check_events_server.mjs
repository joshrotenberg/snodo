import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { EventEmitter, on, once } from "node:events";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { toNodeHandler } from "@modelcontextprotocol/node";
import { createMcpHandler, McpServer } from "@modelcontextprotocol/server";
import { EventsExtension } from "@modelcontextprotocol/server/ext/events";
import { serveStdio, StdioServerTransport } from "@modelcontextprotocol/server/stdio";
import * as z from "zod/v4";

const events = new EventsExtension({ checkIntervalMs: 100 });
const lifecycle = new EventEmitter();
const released = [];
const cancelled = [];
const advanced = new Set();
const livePolls = new Map();
const polledRegions = new Set();
const unicodePollName = "santé.changed";
const unicodePushName = "régional.changed";

for (const [name, region, push] of [
  [unicodePollName, z.string(), false],
  [unicodePushName, z.string().meta({ "x-mcp-header": "Region" }), true],
]) {
  events.registerEvent(name, {
    inputSchema: z.object({ region }),
    payloadSchema: z.object({ region: z.string() }),
    delivery: { push, webhook: false },
    onUnsubscribe(_context, { region }) {
      released.push(region);
      lifecycle.emit("release", region);
    },
    check(_context, { region }, cursor) {
      if (cursor === "before") {
        return { cursor: "after", events: [{ eventId: "poll-1", data: { region } }] };
      }
      if (cursor === "after" && advanced.has(region)) {
        return { cursor: "advanced", events: [{ eventId: "push-2", data: { region } }] };
      }
      return { cursor: cursor ?? "before", events: [] };
    },
  });
}

events.registerEvent("live.changed", {
  inputSchema: z.object({ region: z.string() }),
  payloadSchema: z.object({ region: z.string() }),
  delivery: { push: false, webhook: false },
  check({ subscriptionId }, { region }, cursor) {
    assert.equal(cursor, null);

    const count = (livePolls.get(subscriptionId) ?? 0) + 1;
    livePolls.set(subscriptionId, count);

    const phase = ["prior", "live"][count - 1];
    const batch = phase === undefined ? [] : [{ eventId: `${phase}:${region}`, data: { region } }];
    return { cursor: null, events: batch };
  },
  onUnsubscribe({ subscriptionId }) {
    livePolls.delete(subscriptionId);
  },
});

function checkLivePollCursor(message) {
  if (message.method !== "events/poll" || message.params?.name !== "live.changed") return;

  const { params } = message;
  const { region } = params.arguments;
  const previousPoll = polledRegions.has(region);

  assert.equal(Object.hasOwn(params, "cursor"), previousPoll);
  if (previousPoll) assert.equal(params.cursor, null);
  polledRegions.add(region);
}

function buildServer() {
  const server = new McpServer(
    { name: "official-typescript-events", version: "1.0.0" },
    { extensions: [events] },
  );

  server.registerTool("stream-lifecycle", {
    inputSchema: z.object({ region: z.string(), advance: z.string().optional() }),
    outputSchema: z.object({ released: z.array(z.string()), cancelled: z.array(z.number()) }),
  }, async ({ region, advance }) => {
    if (!released.includes(region)) {
      for await (const [closedRegion] of on(lifecycle, "release", { signal: AbortSignal.timeout(5_000) })) {
        if (closedRegion === region) break;
      }
    }

    if (advance !== undefined) advanced.add(advance);
    return { content: [], structuredContent: { released: [...released], cancelled: [...cancelled] } };
  });

  return server;
}

async function checkSnodo(...args) {
  const client = fileURLToPath(new URL("./events_client.exs", import.meta.url));
  const elixir = process.env.SNODO_ELIXIR ?? "elixir";
  const env = { ...process.env, ERL_FLAGS: process.env.ERL_FLAGS ?? "+S 4:4" };
  const { stdout } = await promisify(execFile)(elixir, [client, ...args], {
    env,
    timeout: 15_000,
    killSignal: "SIGKILL",
  });
  return JSON.parse(stdout);
}

async function checkHttp(build, check, handleRequest) {
  const handler = createMcpHandler(build);
  const listener = createServer(toNodeHandler({
    fetch: (request, context) => handleRequest(request, () => handler.fetch(request, context)),
  }, { onerror: console.error }));
  listener.listen(0, "127.0.0.1");
  await once(listener, "listening");
  try {
    const { port } = listener.address();
    return await check(`http://127.0.0.1:${port}/mcp`);
  } finally {
    try {
      await handler.close();
    } finally {
      await new Promise((resolve) => {
        listener.close(resolve);
        listener.closeAllConnections();
      });
    }
  }
}

async function checkMissingEventsCapability() {
  const posts = [];
  return checkHttp(
    () => new McpServer({ name: "official-typescript-without-events", version: "1.0.0" }),
    async (endpoint) => {
      const result = await checkSnodo("--no-events-http", endpoint);
      assert.ok(posts.some(({ method }) => method === "server/discover"));
      assert.deepEqual(posts.filter(({ header, method }) =>
        [header, method].some((name) => name?.startsWith("events/"))), []);
      assert.ok(posts.every(({ method }) => typeof method === "string"),
        "expected a decoded method for every observed POST");
      return result;
    },
    async (request, forward) => {
      if (request.method === "POST") {
        const post = { header: request.headers.get("mcp-method") };
        posts.push(post);
        post.method = (await request.clone().json()).method;
      }
      return forward();
    },
  );
}

function silenceAfterHeartbeat(response, state) {
  assert.equal(response.headers.get("content-type"), "text/event-stream");
  let pending = "";
  let checkpoint;
  const frames = new TransformStream({
    transform(chunk, controller) {
      if (state.silenced) return;

      pending += chunk;
      let boundary;
      while ((boundary = /\r?\n\r?\n/u.exec(pending))) {
        const end = boundary.index + boundary[0].length;
        const frame = pending.slice(0, end);
        pending = pending.slice(end);

        if (checkpoint !== undefined) {
          // Establish frame loss before the caller starts timing silence from the checkpoint.
          state.silenced = true;
          pending = "";
          controller.enqueue(checkpoint);
          break;
        }

        const data = /^data: (.+)$/mu.exec(frame);
        const message = data && JSON.parse(data[1]);
        if (message?.method === "notifications/events/heartbeat" &&
            message.params.cursor === state.resumeCursor) {
          checkpoint = frame;
        } else {
          controller.enqueue(frame);
        }
      }
    },
  });
  const body = response.body.pipeThrough(new TextDecoderStream())
    .pipeThrough(frames).pipeThrough(new TextEncoderStream());
  return new Response(body, response);
}

async function checkSilentPush() {
  const extension = new EventsExtension({ checkIntervalMs: 50, heartbeatMs: 350 });
  const unsubscribe = new EventEmitter();
  const scenarios = new Map([
    ["replay.changed", { startCursor: "before", resumeCursor: "after-heartbeat", requests: [], opened: [], released: [] }],
    ["cursorless.changed", { startCursor: null, resumeCursor: null, requests: [], opened: [], released: [] }],
  ]);

  for (const [name, state] of scenarios) {
    const streams = new Map();
    extension.registerEvent(name, {
      inputSchema: z.object({}),
      payloadSchema: z.object({}),
      delivery: { push: true, webhook: false },
      onSubscribe({ subscriptionId }) {
        state.opened.push(subscriptionId);
        streams.set(subscriptionId, { resumed: state.requests.length === 2, checks: 0 });
      },
      onUnsubscribe({ subscriptionId }) {
        streams.delete(subscriptionId);
        state.released.push(subscriptionId);
        unsubscribe.emit(name);
      },
      check({ subscriptionId }, _args, cursor) {
        const stream = streams.get(subscriptionId);
        const eventId = stream.resumed ? "resumed" : "initial";
        if (state.startCursor === null) {
          assert.equal(cursor, null);
          stream.checks++;
          return { cursor: null, events: stream.checks === 2 ? [{ eventId, data: {} }] : [] };
        }
        if (cursor === "before") return { cursor: "after-event", events: [{ eventId, data: {} }] };
        if (stream.resumed && cursor === state.resumeCursor) {
          return { cursor: "after-resume", events: [{ eventId, data: {} }] };
        }
        return { cursor: cursor === "after-event" ? state.resumeCursor : cursor, events: [] };
      },
    });
  }

  const build = () => {
    const server = new McpServer(
      { name: "official-typescript-events-reconnect", version: "1.0.0" }, { extensions: [extension] },
    );
    server.registerTool("wait-for-stream-release", {
      inputSchema: z.object({ name: z.enum([...scenarios.keys()]), count: z.int().min(1).max(2) }),
      outputSchema: z.object({ released: z.int() }),
    }, async ({ name, count }) => {
      const state = scenarios.get(name);
      const signal = AbortSignal.timeout(4_000);
      while (state.released.length < count) await once(unsubscribe, name, { signal });
      assert.equal(state.opened.length, count);
      assert.deepEqual(state.released, state.opened);
      return { content: [], structuredContent: { released: state.released.length } };
    });
    return server;
  };

  return checkHttp(build, async (endpoint) => {
    const result = await checkSnodo("--reconnect-http", endpoint);
    for (const [name, state] of scenarios) {
      assert.deepEqual(
        state.requests.map((request) => request.params.cursor), [state.startCursor, state.resumeCursor], name,
      );
      assert.notEqual(state.requests[0].id, state.requests[1].id);
      assert.equal(state.silenced, true, `expected a discarded SDK frame for ${name}`);
      assert.equal(state.opened.length, 2);
      assert.equal(new Set(state.opened).size, 2);
      assert.deepEqual(state.released, state.opened);
    }
    return result;
  }, async (request, forward) => {
    if (request.method !== "POST") return forward();
    const message = await request.clone().json();
    const state = message.method === "events/stream" && scenarios.get(message.params?.name);
    if (!state) return forward();
    const first = state.requests.length === 0;
    state.requests.push(message);
    const response = await forward();
    return first ? silenceAfterHeartbeat(response, state) : response;
  });
}

async function checkSchemaReplacement() {
  const extension = new EventsExtension({ checkIntervalMs: 50 });
  const name = "retyped.changed";
  const register = (replacement) => extension.registerEvent(name, {
    inputSchema: z.object({}),
    payloadSchema: z.object({ value: replacement ? z.number() : z.string() }),
    delivery: { push: true, webhook: false },
    check(_context, _args, cursor) {
      if (!replacement && cursor === "before") {
        return { cursor: "old-head", events: [{ eventId: "old", data: { value: "one" } }] };
      }
      if (replacement && cursor === null) return { cursor: "new-head", events: [] };
      if (replacement && cursor === "new-head") {
        return { cursor: "after-replacement", events: [{ eventId: "new", data: { value: 2 } }] };
      }
      return { cursor, events: [] };
    },
  });
  register(false);

  const build = () => {
    const server = new McpServer(
      { name: "official-typescript-events-replacement", version: "1.0.0" }, { extensions: [extension] },
    );
    server.registerTool("replace-event-schema", {}, () => {
      register(true);
      return { content: [{ type: "text", text: "replaced" }] };
    });
    return server;
  };

  const requests = [];
  return checkHttp(build, async (endpoint) => {
    const result = await checkSnodo("--schema-http", endpoint);
    assert.deepEqual(requests.map((message) => message.method), [
      "events/list", "events/stream", "tools/call", "events/list", "events/stream",
    ]);
    const [, first, replacement, , second] = requests;
    assert.equal(replacement.params.name, "replace-event-schema");
    assert.deepEqual([first.params.name, second.params.name], [name, name]);
    assert.deepEqual([first.params.cursor, second.params.cursor], ["before", null]);
    assert.notEqual(first.id, second.id);
    return result;
  }, async (request, forward) => {
    if (request.method === "POST") {
      const body = await request.clone().json();
      if (["events/list", "events/stream", "tools/call"].includes(body.method)) requests.push(body);
    }
    return forward();
  });
}

if (process.argv[2] === "--serve-stdio") {
  const transport = new StdioServerTransport();
  serveStdio(buildServer, { transport });

  const onmessage = transport.onmessage;
  transport.onmessage = (message) => {
    checkLivePollCursor(message);
    if (message.method === "notifications/cancelled") {
      cancelled.push(message.params.requestId);
    }
    onmessage(message);
  };
} else {
  const stdio = await checkSnodo("--stdio", process.execPath, fileURLToPath(import.meta.url));
  const http = await checkHttp(buildServer, (endpoint) => checkSnodo("--http", endpoint), async (request, forward) => {
    if (request.method === "POST") {
      const message = await request.clone().json();
      checkLivePollCursor(message);
      if (message.method === "events/poll" && message.params.name === unicodePollName) {
        const nameHeader = `=?base64?${Buffer.from(unicodePollName).toString("base64")}?=`;
        assert.equal(request.headers.get("mcp-name"), nameHeader);
      }
      if (message.method === "events/stream") {
        assert.equal(message.params.name, unicodePushName);
        const nameHeader = `=?base64?${Buffer.from(unicodePushName).toString("base64")}?=`;
        const regionHeader = `=?base64?${Buffer.from(message.params.arguments.region).toString("base64")}?=`;
        assert.equal(request.headers.get("mcp-method"), "events/stream");
        assert.equal(request.headers.get("mcp-name"), nameHeader);
        assert.equal(request.headers.get("mcp-param-region"), regionHeader);
      }
    }
    return forward();
  });
  const reconnect = await checkSilentPush();
  const schemaReplacement = await checkSchemaReplacement();
  const missingEventsCapability = await checkMissingEventsCapability();
  console.log(JSON.stringify({ stdio, http, reconnect, schemaReplacement, missingEventsCapability }));
}
