import { execFile } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { toNodeHandler } from "@modelcontextprotocol/node";
import { createMcpHandler, McpServer } from "@modelcontextprotocol/server";
import { EventsExtension } from "@modelcontextprotocol/server/ext/events";
import { serveStdio } from "@modelcontextprotocol/server/stdio";
import * as z from "zod/v4";

const events = new EventsExtension();

for (const [name, region] of [
  ["health.changed", z.string()],
  ["regional.changed", z.string().meta({ "x-mcp-header": "Region" })],
]) {
  events.registerEvent(name, {
    inputSchema: z.object({ region }),
    payloadSchema: z.object({ region: z.string() }),
    delivery: { push: false, webhook: false },
    check(_context, { region }, cursor) {
      if (cursor === "before") {
        return { cursor: "after", events: [{ eventId: "poll-1", data: { region } }] };
      }
      return { cursor: cursor ?? "before", events: [] };
    },
  });
}

const buildServer = () => new McpServer(
  { name: "official-typescript-events", version: "1.0.0" },
  { extensions: [events] },
);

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
  const listener = createServer(toNodeHandler(handler));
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
  serveStdio(buildServer);
} else {
  const stdio = await checkSnodo("--stdio", process.execPath, fileURLToPath(import.meta.url));
  const http = await checkHttp();
  console.log(JSON.stringify({ stdio, http }));
}
