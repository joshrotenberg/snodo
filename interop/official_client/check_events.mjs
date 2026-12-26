import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { EventEmitter, on, once } from "node:events";
import path from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { EventsClientExtension, verifyWebhookRequest } from "@modelcontextprotocol/client/ext/events";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const project = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const fixture = path.join(project, "interop/official_client/events_fixture.exs");
const elixir = process.env.SNODO_ELIXIR ?? "elixir";
const env = { ...process.env, ERL_FLAGS: process.env.ERL_FLAGS ?? "+S 4:4" };
const protocol = "2026-07-28";
const subscriptionKey = "io.modelcontextprotocol/subscriptionId";
const region = "Région 1";
const expectedHeader = "=?base64?" + Buffer.from(region).toString("base64") + "?=";

function observe() {
  const values = [];
  const updates = new EventEmitter();
  return {
    values,
    record(value) {
      values.push(value);
      updates.emit("value", value);
    },
    async waitFor(predicate, timeout = 10_000) {
      const existing = values.find(predicate);
      if (existing !== undefined) return existing;
      for await (const [value] of on(updates, "value", { signal: AbortSignal.timeout(timeout) })) {
        if (predicate(value)) return value;
      }
    },
  };
}

function observeStderr(stream) {
  const lines = createInterface({ input: stream });
  const closed = observe();
  let diagnostics = "";
  lines.on("line", (line) => {
    diagnostics = (diagnostics + line + "\n").slice(-16_384);
    const prefix = "events fixture closed ";
    if (line.startsWith(prefix)) closed.record(JSON.parse(line.slice(prefix.length)));
  });
  return { closed, diagnostics: () => diagnostics, close: () => lines.close() };
}

function observeTraffic(transport) {
  const received = observe();
  const sent = [];
  const onmessage = transport.onmessage.bind(transport);
  transport.onmessage = (message, ...args) => {
    received.record(structuredClone(message));
    return onmessage(message, ...args);
  };
  const send = transport.send.bind(transport);
  transport.send = (message, ...args) => {
    sent.push(structuredClone(message));
    return send(message, ...args);
  };
  return { sent, received };
}

function within(promise, timeout) {
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Events acceptance timed out")), timeout);
  });
  return Promise.race([promise, deadline]).finally(() => clearTimeout(timer));
}

async function withCleanup(check, cleanup) {
  let failure;
  try {
    return await check();
  } catch (error) {
    failure = error;
    throw error;
  } finally {
    try {
      await cleanup();
    } catch (error) {
      if (failure) throw new AggregateError([failure, error], "Events acceptance and cleanup both failed");
      throw error;
    }
  }
}

async function verifyRefusal(endpoint, exchange, { mirror, argument = region, code, status }) {
  const headers = new Headers(exchange.headers);
  headers.set("mcp-param-region", mirror);
  const body = structuredClone(exchange.body);
  body.id = `rejected-${code}`;
  body.params.arguments.region = argument;
  const response = await fetch(endpoint, {
    method: "POST", headers, body: JSON.stringify(body), signal: AbortSignal.timeout(10_000),
  });
  assert.match(response.headers.get("content-type"), /^application\/json/);
  if (status) assert.equal(response.status, status);
  const reply = await response.json();
  assert.equal(reply.id, body.id);
  assert.equal(reply.error.code, code);
}

async function exercise(transport, name, fixtureOutput, http) {
  const events = new EventsClientExtension();
  const client = new Client({ name: "snodo-events-check", version: "1.0.0" }, {
    extensions: [events], versionNegotiation: { mode: { pin: protocol } },
  });

  return withCleanup(async () => {
    await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
    return within(verify(client, events, transport, name, fixtureOutput, http), 35_000);
  }, () => client.close());
}

async function verify(client, events, transport, name, fixtureOutput, http) {
  assert.equal(client.getProtocolEra(), "modern");
  const wire = observeTraffic(transport);

  const catalog = await events.list();
  assert.deepEqual(catalog.events.map((event) => [event.name, event.delivery]), [
    ["counter.changed", ["push"]],
    ["health.changed", ["poll"]],
  ]);
  for (const descriptor of catalog.events) {
    assert.equal(descriptor.inputSchema.properties.region["x-mcp-header"], "Region");
  }

  const poll = await events.subscribe({
    name: "health.changed", delivery: "poll", cursor: "before",
    maxAgeMs: 300_000, arguments: { region },
  });

  try {
    const { value } = await poll[Symbol.asyncIterator]().next();
    assert.equal(value.eventId, "polled");
    assert.deepEqual(value.data, { region });
    const pollRequest = wire.sent.find((message) => message.method === "events/poll");
    assert.ok(pollRequest);
    const pollReply = await wire.received.waitFor((message) => message.id === pollRequest.id);
    assert.equal(pollReply.result.cursor, "after");
  } finally {
    await poll.cancel();
  }

  const gaps = [];
  const options = { name: "counter.changed", delivery: "push", arguments: { region }, maxAgeMs: 300_000 };
  const push = await events.subscribe({ ...options, cursor: "stale", onGap: (cursor) => gaps.push(cursor) });
  const request = wire.sent.find((message) => message.method === "events/stream");
  assert.ok(request);
  assert.equal(request.params.cursor, "stale");
  assert.ok(Number.isSafeInteger(request.params.maxAgeMs) && request.params.maxAgeMs >= options.maxAgeMs);

  try {
    const { value } = await push[Symbol.asyncIterator]().next();
    assert.equal(value.eventId, "pushed");
    assert.equal(value.cursor, "after");
    assert.deepEqual(value.data, { region });
    assert.deepEqual(gaps, ["before"]);

    const belongsToPush = (message) => message.params?._meta?.[subscriptionKey] === request.id;
    await wire.received.waitFor((message) => belongsToPush(message) &&
      message.method === "notifications/events/heartbeat");
    const frames = wire.received.values.filter(belongsToPush);
    assert.deepEqual(frames.slice(0, 3).map((message) => message.method), [
      "notifications/events/active", "notifications/events/event", "notifications/events/heartbeat",
    ]);
    const [active, event, heartbeat] = frames;
    assert.deepEqual(active.params, {
      cursor: "before", truncated: true, heartbeatMs: 30_000, _meta: { [subscriptionKey]: request.id },
    });
    assert.equal(event.params.cursor, "after");
    assert.equal(heartbeat.params.cursor, "caught-up");
  } finally {
    await push.cancel();
  }

  const close = await fixtureOutput.closed.waitFor((value) => value.id === request.id, 10_000);
  assert.equal(close.reason, name === "stdio" ? "cancelled" : "disconnected");

  const replacement = await events.subscribe({ ...options, cursor: "after" });
  try {
    await assert.rejects(events.subscribe({ ...options, arguments: { region: "over-quota" } }),
      (error) => error.kind === "resourceExhausted");

    if (http) {
      for (const method of ["events/poll", "events/stream"]) {
        const exchange = http.exchanges.find((candidate) => candidate.body.method === method);
        assert.ok(exchange);
        assert.equal(exchange.headers.get("mcp-name"), exchange.body.params.name);
        assert.equal(exchange.headers.get("mcp-param-region"), expectedHeader);
        assert.equal(exchange.body.params.arguments.region, region);
      }

      const exchange = http.exchanges.find((candidate) => candidate.body.id === request.id);
      assert.ok(exchange);
      await verifyRefusal(http.endpoint, exchange, { mirror: "mismatched", code: -32020, status: 400 });
      await verifyRefusal(http.endpoint, exchange, { mirror: "denied", argument: "denied", code: -32024 });
    }
  } finally {
    await replacement.cancel();
  }

  return {
    transport: name, poll: "polled", push: "pushed", gap: gaps[0], heartbeat: "caught-up",
    cancellation: close.reason, quota: "resourceExhausted", mirroredHeaders: Boolean(http),
  };
}

async function stdio() {
  const transport = new StdioClientTransport({
    command: elixir, args: [fixture, "--stdio"], cwd: project, env, stderr: "pipe",
  });
  const output = observeStderr(transport.stderr);
  try {
    return await exercise(transport, "stdio", output);
  } catch (error) {
    process.stderr.write(output.diagnostics());
    throw error;
  } finally {
    output.close();
  }
}

async function http(name) {
  const child = spawn(elixir, [fixture, `--${name}`], { cwd: project, env, stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "exit");
  const lines = createInterface({ input: child.stdout });
  const output = observeStderr(child.stderr);

  return withCleanup(async () => {
    try {
      const { url } = await Promise.race([
        once(lines, "line", { signal: AbortSignal.timeout(10_000) }).then(([line]) => JSON.parse(line)),
        exited.then(([code, signal]) => { throw new Error(`Events fixture exited before readiness: ${signal ?? code}`); }),
      ]);
      const endpoint = new URL(url);
      assert.equal(endpoint.hostname, "127.0.0.1");
      const exchanges = [];
      const transport = new StreamableHTTPClientTransport(endpoint, {
        fetch: async (input, init) => {
          const request = new Request(input, init);
          if (["events/poll", "events/stream"].includes(request.headers.get("mcp-method"))) {
            exchanges.push({ headers: new Headers(request.headers), body: await request.clone().json() });
          }
          return fetch(input, init);
        },
      });

      return await exercise(transport, name, output, { endpoint, exchanges });
    } catch (error) {
      process.stderr.write(output.diagnostics());
      throw error;
    }
  }, async () => {
    child.stdin.end();
    const timer = setTimeout(() => child.kill("SIGKILL"), 8_000);
    try {
      const [code, signal] = await exited;
      assert.equal(code, 0, `Events fixture exited uncleanly: ${signal ?? code}\n${output.diagnostics()}`);
    } finally {
      clearTimeout(timer);
      lines.close();
      output.close();
    }
  });
}

async function webhook() {
  const { stdout } = await promisify(execFile)(elixir, [fixture, "--webhook"], {
    cwd: project, env, timeout: 10_000,
  });
  const sample = JSON.parse(stdout);
  const { event, retry, gap, terminated, verification } = sample.attempts;
  const request = (attempt) => new Request("https://receiver.example.invalid/events", attempt);
  const known = (secret) => ({
    forSubscription: (id) => id === sample.subscription_id ? [secret] : undefined,
    pending: () => [],
  });

  const delivered = await verifyWebhookRequest(request(event), known(sample.current));
  assert.equal(delivered.kind, "event");
  assert.equal(delivered.subscriptionId, sample.subscription_id);
  assert.equal(delivered.webhookId, event.headers["webhook-id"]);
  assert.equal(delivered.event.eventId, "webhook-event");
  assert.deepEqual(delivered.event.data, { region });

  // The same signed attempt verifies with either key during rotation.
  assert.equal((await verifyWebhookRequest(request(event), known(sample.previous))).kind, "event");

  assert.equal(retry.body, event.body);
  assert.equal(retry.headers["webhook-id"], event.headers["webhook-id"]);
  assert.notEqual(retry.headers["webhook-timestamp"], event.headers["webhook-timestamp"]);
  assert.notEqual(retry.headers["webhook-signature"], event.headers["webhook-signature"]);
  assert.equal((await verifyWebhookRequest(request(retry), known(sample.current))).kind, "event");

  const verifiedGap = await verifyWebhookRequest(request(gap), known(sample.current));
  assert.equal(verifiedGap.kind, "gap");
  assert.equal(verifiedGap.cursor, "new-position");

  const verifiedTermination = await verifyWebhookRequest(request(terminated), known(sample.current));
  assert.equal(verifiedTermination.kind, "terminated");
  assert.equal(verifiedTermination.error.code ?? verifiedTermination.error.protocolError?.code, -32024);

  const challenge = await verifyWebhookRequest(request(verification), {
    forSubscription: () => undefined,
    pending: () => [sample.current],
  });
  assert.equal(challenge.kind, "verification");
  assert.deepEqual(await challenge.response.json(), { challenge: "fixture-nonce" });

  const modified = { ...event, body: event.body + " " };
  const refused = await verifyWebhookRequest(request(modified), known(sample.current));
  assert.equal(refused.kind, "rejected");
  assert.equal(refused.response.status, 401);

  return { event: delivered.kind, retry: true, rotation: true, gap: true, terminated: true, verification: true };
}

const args = process.argv.slice(2);
const modes = ["stdio", "http", "plug", "webhook"];
assert.ok(args.length === 0 || (args.length === 1 && modes.some((mode) => args[0] === `--${mode}`)),
  "usage: npm run check:events -- [--stdio|--http|--plug|--webhook]");
const selected = args.length === 0 ? modes : [args[0].slice(2)];
const results = { events: [] };
for (const mode of selected) {
  if (mode === "webhook") results.webhookMessages = await webhook();
  else results.events.push(await (mode === "stdio" ? stdio() : http(mode)));
}
process.stdout.write(JSON.stringify(results) + "\n");
