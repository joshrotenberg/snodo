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

for (const [name, region, push] of [
  ["health.changed", z.string(), false],
  ["regional.changed", z.string().meta({ "x-mcp-header": "Region" }), true],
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

async function checkHttp() {
  const handler = createMcpHandler(buildServer);
  const listener = createServer(toNodeHandler({
    async fetch(request, context) {
      if (request.method === "POST") checkLivePollCursor(await request.clone().json());
      return handler.fetch(request, context);
    },
  }, { onerror: console.error }));
  listener.listen(0, "127.0.0.1");
  await once(listener, "listening");
  try {
    const { port } = listener.address();
    return await checkSnodo("--http", `http://127.0.0.1:${port}/mcp`);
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
  const http = await checkHttp();
  console.log(JSON.stringify({ stdio, http }));
}
