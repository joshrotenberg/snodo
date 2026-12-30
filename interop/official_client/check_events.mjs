import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { EventEmitter, on, once } from "node:events";
import { createServer } from "node:http";
import path from "node:path";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { Client, ProtocolError, SdkHttpError, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { EventsClientExtension, verifyWebhookRequest } from "@modelcontextprotocol/client/ext/events";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";
import * as z from "zod/v4";

const project = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const fixture = path.join(project, "interop/official_client/events_fixture.exs");
const elixir = process.env.SNODO_ELIXIR ?? "elixir";
const env = { ...process.env, ERL_FLAGS: process.env.ERL_FLAGS ?? "+S 4:4" };
const protocol = "2026-07-28";
const subscriptionKey = "io.modelcontextprotocol/subscriptionId";
const pushNotificationMethods = new Set([
  "notifications/events/active", "notifications/events/event", "notifications/events/heartbeat",
  "notifications/events/error", "notifications/events/terminated",
]);
const addedType = "catalog.added";
const cursorlessType = "cursorless.changed";
const retiringType = "retiring.changed";
const retiringHttpAbort = Symbol("retiring HTTP request aborted");
const region = "Région 1";
const idleCursorlessRegion = "Idle cursorless region";
const expectedHeader = "=?base64?" + Buffer.from(region).toString("base64") + "?=";
const pollEvent = "santé.changed";
const pollIntervalFloorMs = 2_000;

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

function observeTraffic(transport, timeline = []) {
  const received = observe();
  const sent = [];
  const times = new WeakMap();
  const onmessage = transport.onmessage.bind(transport);
  transport.onmessage = (message, ...args) => {
    const snapshot = structuredClone(message);
    times.set(snapshot, performance.now());
    timeline.push(snapshot);
    received.record(snapshot);
    return onmessage(message, ...args);
  };
  const send = transport.send.bind(transport);
  transport.send = (message, ...args) => {
    const snapshot = structuredClone(message);
    times.set(snapshot, performance.now());
    timeline.push(snapshot);
    sent.push(snapshot);
    return send(message, ...args);
  };
  return { sent, received, timeline, times };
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

async function verifyRefusal(endpoint, exchange, {
  header = "mcp-param-region", mirror, argument = region, code, status, message,
}) {
  const headers = new Headers(exchange.headers);
  headers.set(header, mirror);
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
  if (message !== undefined) assert.equal(reply.error.message, message);
}

async function exercise(transport, name, fixtureOutput, http) {
  const events = new EventsClientExtension({ pollIntervalFloorMs });
  const client = new Client({ name: "snodo-events-check", version: "1.0.0" }, {
    extensions: [events], versionNegotiation: { mode: { pin: protocol } },
  });

  return withCleanup(async () => {
    await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
    return within(verify(client, events, transport, name, fixtureOutput, http), 35_000);
  }, () => client.close());
}

async function verifyLivePoll(events, wire, omitCursor) {
  const gaps = [];
  const poll = await events.subscribe({
    name: "live.changed", delivery: "poll", arguments: { region }, onGap: (cursor) => gaps.push(cursor),
  });

  try {
    const iterator = poll[Symbol.asyncIterator]();
    for (const id of ["live-1", "live-2"]) {
      const { value } = await within(iterator.next(), 10_000);
      assert.equal(value.eventId, id);
      assert.deepEqual(value.data, { region });
    }
    assert.equal(poll.cursor, null);
    assert.deepEqual(gaps, []);

    const requests = wire.sent.filter((message) =>
      message.method === "events/poll" && message.params.name === "live.changed");
    assert.equal(requests.length, 3);
    const replies = await Promise.all(requests.map(({ id }) =>
      wire.received.waitFor((message) => message.id === id)));

    const batches = replies.map(({ result }, index) => {
      assert.equal(requests[index].params.cursor, null);
      const hasCursor = !omitCursor || index !== 1;
      assert.equal(Object.hasOwn(result, "cursor"), hasCursor);
      assert.equal(result.cursor, hasCursor ? null : undefined);
      assert.equal(result.truncated, false);
      return [result.events.map((event) => event.eventId), result.hasMore, result.nextPollMs];
    });
    assert.deepEqual(batches, [
      [[], false, 3_500],
      [["live-1"], true, 60_000],
      [["live-2"], false, 60_000],
    ]);

    const [initial] = replies;
    const waitMs = wire.times.get(requests[1]) - wire.times.get(initial);
    const expectedWaitMs = initial.result.nextPollMs;
    // Allow scheduling slack without accepting an added client floor.
    assert.ok(waitMs >= expectedWaitMs - 100 && waitMs <= expectedWaitMs + 1_500,
      `live poll waited ${Math.round(waitMs)}ms after the server requested ${expectedWaitMs}ms`);
    return Math.round(waitMs);
  } finally {
    await poll.cancel();
  }
}

async function verifyEmptyPollPages(events, wire) {
  const start = wire.sent.length;
  const gaps = [];
  const poll = await events.subscribe({
    name: pollEvent, delivery: "poll", arguments: { region }, cursor: "empty-start",
    onGap: (cursor) => gaps.push(cursor),
  });

  try {
    const { value } = await within(poll[Symbol.asyncIterator]().next(), 6_000);
    assert.equal(value.eventId, "after-empty-pages");
    assert.deepEqual(value.data, { region });

    const requests = wire.sent.slice(start).filter((message) => message.method === "events/poll");
    assert.deepEqual(requests.map((message) => message.params.cursor),
      ["empty-start", "empty-filtered", "empty-reset"]);
    const [filtered, truncated] = await Promise.all(requests.slice(0, 2).map((request) =>
      wire.received.waitFor((message) => message.id === request.id)));
    assert.deepEqual(filtered.result, {
      resultType: "complete", events: [], cursor: "empty-filtered",
      truncated: false, hasMore: true, nextPollMs: 60_000,
    });
    assert.deepEqual(truncated.result, {
      resultType: "complete", events: [], cursor: "empty-reset",
      truncated: true, hasMore: true, nextPollMs: 60_000,
    });

    const drainMs = wire.times.get(requests[1]) - wire.times.get(filtered);
    const backoffMs = wire.times.get(requests[2]) - wire.times.get(truncated);
    // Leave room for CI scheduling delays while distinguishing immediate drain from the floor.
    assert.ok(drainMs < 1_000, `empty advancing page waited ${drainMs}ms before the next poll`);
    assert.ok(backoffMs >= pollIntervalFloorMs - 100 && backoffMs < pollIntervalFloorMs + 1_000,
      `empty truncated page waited ${backoffMs}ms around a ${pollIntervalFloorMs}ms floor`);
    assert.deepEqual(gaps, ["empty-reset"]);
  } finally {
    await poll.cancel();
  }
}

async function verifyCursorlessPollDedup(events, wire) {
  const start = wire.sent.length;
  const options = { name: "live.changed", delivery: "poll", arguments: { region: "Dedup region" } };
  const requests = () => wire.sent.slice(start).filter((message) => message.method === "events/poll");
  const primary = await events.subscribe(options);
  let peer;

  try {
    // Let the SDK process the repeat before the application reads the original occurrence.
    const afterDuplicate = await wire.received.waitFor((message) =>
      message.result?.events?.some((event) => event.eventId === "after-duplicate"));
    assert.equal(requests().length, 3);

    // The primary subscription remains open, but its final page parks its next poll.
    peer = await events.subscribe(options);
    const polls = requests();
    assert.equal(polls.length, 4);
    const [initial, repeated, followingPoll, peerPoll] = polls;
    assert.equal(afterDuplicate.id, followingPoll.id);
    for (const request of polls) {
      assert.equal(request.params.name, options.name);
      assert.deepEqual(request.params.arguments, options.arguments);
      assert.equal(request.params.cursor, null);
    }

    const [first, duplicate, other] = await Promise.all(
      [initial, repeated, peerPoll].map((request) =>
        wire.received.waitFor((message) => message.id === request.id)),
    );
    assert.equal(first.result.events.length, 1);
    assert.equal(first.result.events[0].eventId, "shared-live");
    assert.deepEqual(duplicate.result.events, first.result.events);
    assert.deepEqual(other.result.events, first.result.events);
    for (const reply of [first, duplicate, other, afterDuplicate]) {
      assert.equal(reply.result.cursor, null);
      assert.equal(reply.result.truncated, false);
      assert.equal(reply.result.nextPollMs, 60_000);
    }
    assert.equal(first.result.hasMore, true);
    assert.equal(duplicate.result.hasMore, true);
    assert.equal(afterDuplicate.result.hasMore, false);
    assert.equal(other.result.hasMore, false);

    const drainMs = wire.times.get(repeated) - wire.times.get(first);
    const backoffMs = wire.times.get(followingPoll) - wire.times.get(duplicate);
    assert.ok(drainMs < 1_000, `new cursorless event waited ${drainMs}ms before the next poll`);
    assert.ok(backoffMs >= pollIntervalFloorMs - 100 && backoffMs < pollIntervalFloorMs + 1_000,
      `duplicate-only cursorless page waited ${backoffMs}ms around a ${pollIntervalFloorMs}ms floor`);

    const primaryIterator = primary[Symbol.asyncIterator]();
    const { value: original } = await within(primaryIterator.next(), 5_000);
    const { value: following } = await within(primaryIterator.next(), 5_000);
    const { value: peerEvent } = await within(peer[Symbol.asyncIterator]().next(), 5_000);
    assert.equal(original.eventId, "shared-live");
    assert.equal(following.eventId, "after-duplicate");
    assert.deepEqual(peerEvent, original);
  } finally {
    await Promise.all([primary.cancel(), peer?.cancel()]);
  }
}

async function verifyCursorlessPush(events, wire, fixtureOutput) {
  const sentStart = wire.sent.length;
  const receivedStart = wire.received.values.length;
  const gaps = [];
  const push = await events.subscribe({
    name: cursorlessType, delivery: "push", arguments: { region },
    onGap: (cursor) => gaps.push(cursor),
  });
  const request = wire.sent.slice(sentStart).find((message) => message.method === "events/stream");
  try {
    assert.ok(request);
    assert.equal(request.params.name, cursorlessType);
    assert.equal(request.params.cursor ?? null, null);
    const iterator = push[Symbol.asyncIterator]();
    const { value: before } = await within(iterator.next(), 5_000);
    const { value: after } = await within(iterator.next(), 5_000);
    assert.deepEqual([before.eventId, after.eventId], ["live-before-gap", "live-after-gap"]);
    assert.deepEqual([before.cursor, after.cursor], [null, null]);
    assert.deepEqual(after.data, { region });

    const belongsToStream = (message) => message.params?._meta?.[subscriptionKey] === request.id;
    const heartbeat = await wire.received.waitFor((message) =>
      belongsToStream(message) && message.method === "notifications/events/heartbeat");
    const frames = wire.received.values.filter(belongsToStream);
    assert.deepEqual(frames.slice(0, 5).map((message) => message.method), [
      "notifications/events/active", "notifications/events/event", "notifications/events/active",
      "notifications/events/event", "notifications/events/heartbeat",
    ]);
    const [active, first, gap, second] = frames;
    const position = {
      cursor: null, truncated: false, heartbeatMs: 30_000, _meta: { [subscriptionKey]: request.id },
    };
    assert.deepEqual([active.params, gap.params], [position, position]);
    assert.deepEqual([first.params.eventId, second.params.eventId], [before.eventId, after.eventId]);
    assert.equal(heartbeat.params.cursor, null);
    assert.deepEqual(wire.received.values.slice(receivedStart).filter((message) =>
      message.method === "notifications/events/active"), [active, gap]);
    assert.deepEqual(gaps, []);
  } finally {
    await push.cancel();
  }
  await fixtureOutput.closed.waitFor((value) => value.id === request.id, 10_000);
  assert.deepEqual(wire.sent.slice(sentStart).filter((message) => message.method === "events/stream"),
    [request]);
}

async function verifyPlugSubscriptionCapacity(client, events, wire, fixtureOutput, exchanges) {
  const options = { name: cursorlessType, delivery: "push", arguments: { region } };
  const filter = { eventsListChanged: true };
  const listen = () => client.listen(filter, { timeout: 5_000 });
  const push = await events.subscribe(options);
  const pushRequest = wire.sent.findLast((message) => message.method === "events/stream");

  try {
    const { value } = await within(push[Symbol.asyncIterator]().next(), 5_000);
    assert.equal(value.eventId, "live-before-gap");

    await assert.rejects(listen, (error) => {
      const refused = wire.sent.findLast((message) => message.method === "subscriptions/listen");
      const exchange = exchanges.find(({ body }) => body.id === refused.id);
      assert.ok(exchange, "expected an HTTP response to the refused listener");

      // Plug can commit SSE headers while the executor is still running.
      const sse = exchange.status === 200;
      const mediaType = exchange.contentType?.split(";", 1)[0].trim().toLowerCase();
      if (sse) {
        assert.equal(mediaType, "text/event-stream");
        assert.ok(error instanceof ProtocolError);
      } else {
        assert.equal(exchange.status, 503);
        assert.equal(mediaType, "application/json");
        assert.ok(error instanceof SdkHttpError);
        assert.equal(error.data.status, exchange.status);
      }
      const reply = sse
        ? wire.received.values.find((message) => message.id === refused.id)
        : JSON.parse(error.data.text);
      assert.ok(reply, "expected a subscription capacity error from Plug");
      assert.equal(reply.id, refused.id);
      assert.deepEqual(reply.error, { code: -32603, message: "Server subscription capacity exhausted" });
      if (sse) {
        assert.equal(error.code, reply.error.code);
        assert.equal(error.message, reply.error.message);
      }
      return true;
    });
  } finally {
    await push.cancel();
  }

  const close = await fixtureOutput.closed.waitFor((value) => value.id === pushRequest.id);
  assert.equal(close.reason, "disconnected");

  const replacement = await listen();
  const listenRequest = wire.sent.findLast((message) => message.method === "subscriptions/listen");
  const listenExchange = exchanges.find(({ body }) => body.id === listenRequest?.id);
  try {
    assert.ok(listenExchange, "expected an HTTP exchange for the acknowledged listener");
    const acknowledgement = await wire.received.waitFor((message) =>
      message.method === "notifications/subscriptions/acknowledged" &&
      message.params?._meta?.[subscriptionKey] === listenRequest.id);
    assert.deepEqual(acknowledgement.params.notifications, filter);

    await assert.rejects(events.subscribe(options), (error) => error.kind === "resourceExhausted");
    const refused = wire.sent.findLast((message) => message.method === "events/stream");
    const reply = await wire.received.waitFor((message) => message.id === refused.id);
    assert.equal(reply.error.code, -32025);
    assert.deepEqual(reply.error.data, { limit: "subscriptions", max: 1 });
    assert.equal(listenExchange.signal.aborted, false);
    await verifyPlugCatalogRefresh(client, events, wire, listenExchange);
  } finally {
    await replacement.close();
  }

  assert.equal(await replacement.closed, "local");
  assert.equal(listenExchange.signal.aborted, true);
  assert.ok(wire.sent.some((message) =>
    message.method === "notifications/cancelled" && message.params.requestId === listenRequest.id));

  const reopened = await openPushAfterListenerClose(events, options);
  const reopenedRequest = wire.sent.findLast((message) => message.method === "events/stream");
  try {
    const { value } = await within(reopened[Symbol.asyncIterator]().next(), 5_000);
    assert.equal(value.eventId, "live-before-gap");
  } finally {
    await reopened.cancel();
  }
  const reopenedClose = await fixtureOutput.closed.waitFor((value) => value.id === reopenedRequest.id);
  assert.equal(reopenedClose.reason, "disconnected");
}

async function verifyPlugCatalogRefresh(client, events, wire, listenExchange) {
  const before = await events.list();
  const namesBefore = before.events.map((event) => event.name);
  assert.ok(!namesBefore.includes(retiringType));

  const method = "notifications/events/list_changed";
  const notices = observe();
  client.setNotificationHandler(method, {
    params: z.object({ _meta: z.object({ [subscriptionKey]: z.union([z.string(), z.number()]) }) }),
  }, (params) => notices.record(params));
  try {
    const refresh = notices.waitFor(() => true, 5_000).then((notice) => {
      const id = listenExchange.body.id;
      assert.equal(notice._meta[subscriptionKey], id);
      const frame = sseFrames(listenExchange.sse ?? "").find((message) => message.method === method);
      assert.equal(frame?.params?._meta?.[subscriptionKey], id, "expected the notice on the listener response");
      return events.list();
    });
    const [refreshed, restored] = await Promise.all([
      refresh, within(client.callTool({ name: "catalog_restore", arguments: {} }), 5_000),
    ]);
    assert.deepEqual(restored.content, [{ type: "text", text: "restored" }]);
    assert.deepEqual(refreshed.events.map((event) => event.name),
      [...namesBefore, retiringType].sort());
    const frames = wire.received.values.filter((message) => message.method === method);
    assert.equal(frames.length, 1, "expected one catalog notice across SDK responses");
  } finally {
    client.removeNotificationHandler(method);
  }
}

async function openPushAfterListenerClose(events, options) {
  // The SDK closes the local stream before Plug observes the disconnect and releases its slot.
  const deadline = performance.now() + 5_000;
  let quotaError;
  for (;;) {
    const remaining = deadline - performance.now();
    if (remaining <= 0) throw quotaError ?? new Error("Plug subscription capacity wait timed out");

    const opening = events.subscribe(options);
    try {
      return await within(opening, remaining);
    } catch (error) {
      if (error.kind !== "resourceExhausted" || error.data?.limit !== "subscriptions") {
        // The SDK can still return a handle after the local timeout.
        void opening.then((subscription) => subscription.cancel()).catch(() => {});
        throw error;
      }
      quotaError = error;
      await delay(25);
    }
  }
}

function verifyTerminatedFrames(frames, id) {
  assert.deepEqual(frames.map((message) => message.method ?? message.id), [
    "notifications/events/active", "notifications/events/terminated", id,
  ]);
  const [active, terminated, final] = frames;
  assert.equal(active.params._meta[subscriptionKey], id);
  assert.equal(terminated.params._meta[subscriptionKey], id);
  assert.deepEqual(terminated.params.error, {
    code: -32023, message: "Event type removed", data: { kind: "event" },
  });
  const { _meta, ...result } = final.result ?? {};
  assert.deepEqual({ ...final, result }, {
    jsonrpc: "2.0", id, result: { resultType: "complete" },
  });
  assert.equal(_meta?.[subscriptionKey], id);
  return terminated;
}

async function verifyRemovedPush(client, events, wire, fixtureOutput) {
  const startingAt = wire.sent.length;
  const push = await events.subscribe({ name: retiringType, delivery: "push", arguments: { region } });
  try {
    const iteratorRejected = Symbol("iterator rejected");
    await assert.rejects(within(push[Symbol.asyncIterator]().next(), 10_000), (error) => {
      wire.timeline.push(iteratorRejected);
      return error.kind === "notFound" && error.data?.kind === "event";
    });

    const stream = wire.sent.slice(startingAt).find((message) => message.method === "events/stream");
    assert.ok(stream);
    assert.equal(stream.params.name, retiringType);
    const final = await wire.received.waitFor((message) => message.id === stream.id);

    const beforeFinal = wire.timeline.slice(0, wire.timeline.indexOf(final));
    const cancelled = beforeFinal.some((message) => message === retiringHttpAbort ||
      (message.method === "notifications/cancelled" && message.params?.requestId === stream.id));
    assert.equal(cancelled, false, "SDK cancelled the Events stream before its final response");

    const refresh = wire.sent.slice(wire.sent.indexOf(stream) + 1)
      .filter((message) => message.method === "events/list");
    assert.equal(refresh.length, 1);
    const refreshed = await wire.received.waitFor((message) => message.id === refresh[0].id);
    assert.deepEqual(refreshed.result.events.map((event) => event.name),
      [addedType, "counter.changed", cursorlessType, "live.changed", pollEvent]);
    await fixtureOutput.closed.waitFor((value) => value.id === stream.id, 10_000);
    // A later stdout response gives the stdio observer a checkpoint after completion.
    await within(client.discover(), 5_000);

    const frames = wire.received.values.filter((message) =>
      message.id === stream.id || message.params?._meta?.[subscriptionKey] === stream.id ||
      message.result?._meta?.[subscriptionKey] === stream.id);
    const terminated = verifyTerminatedFrames(frames, stream.id);
    const recovery = [terminated, refresh[0], refreshed, iteratorRejected];
    assert.deepEqual(wire.timeline.filter((entry) => recovery.includes(entry)), recovery);

    const streams = wire.sent.slice(startingAt).filter((message) => message.method === "events/stream");
    assert.deepEqual(streams, [stream]);
  } finally {
    await push.cancel();
  }
}

async function verify(client, events, transport, name, fixtureOutput, http) {
  assert.equal(client.getProtocolEra(), "modern");
  const wire = observeTraffic(transport, http?.timeline);

  const catalog = await events.list();
  assert.deepEqual(catalog.events.map((event) => [event.name, event.delivery]), [
    ["counter.changed", ["push"]],
    [cursorlessType, ["push"]],
    ["live.changed", ["poll"]],
    ["retiring.changed", ["push"]],
    [pollEvent, ["poll"]],
  ]);
  for (const descriptor of catalog.events) {
    assert.equal(descriptor.inputSchema.properties.region["x-mcp-header"], "Region");
  }

  const pollGaps = [];
  const poll = await events.subscribe({
    name: pollEvent, delivery: "poll", cursor: "stale",
    maxAgeMs: 300_000, arguments: { region }, onGap: (cursor) => pollGaps.push(cursor),
  });
  let stalePollWaitMs;

  try {
    const { value } = await within(poll[Symbol.asyncIterator]().next(), 5_000);
    assert.equal(value.eventId, "polled");
    assert.deepEqual(value.data, { region });
    assert.deepEqual(pollGaps, ["before"]);

    const requests = wire.sent.filter((message) =>
      message.method === "events/poll" && message.params.name === pollEvent);
    assert.deepEqual(requests.map((message) => message.params.cursor), ["stale", "before"]);

    const stale = await wire.received.waitFor((message) => message.id === requests[0].id);
    assert.deepEqual(stale.result, {
      resultType: "complete", events: [], cursor: "before", truncated: true,
      hasMore: false, nextPollMs: 1_000,
    });
    const waitMs = wire.times.get(requests[1]) - wire.times.get(stale);
    // Allow scheduling slack while distinguishing the floor from the sum of both delays.
    assert.ok(waitMs >= pollIntervalFloorMs - 100 && waitMs <= pollIntervalFloorMs + 800,
      `stale poll waited ${Math.round(waitMs)}ms after a ${stale.result.nextPollMs}ms hint with a ${pollIntervalFloorMs}ms floor`);
    stalePollWaitMs = Math.round(waitMs);
    const resumed = await wire.received.waitFor((message) => message.id === requests[1].id);
    assert.equal(resumed.result.cursor, "after");
    assert.equal(resumed.result.truncated, false);
  } finally {
    await poll.cancel();
  }

  const omitLivePollCursor = name === "http";
  const livePollWaitMs = await verifyLivePoll(events, wire, omitLivePollCursor);
  await verifyEmptyPollPages(events, wire);
  await verifyCursorlessPollDedup(events, wire);

  const gaps = [];
  const reports = [];
  const pushError = { code: -32603, message: "Temporary upstream failure" };
  client.onerror = (error) => reports.push(error);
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
    assert.deepEqual(reports.map((error) => error.cause?.code), [pushError.code]);
    assert.ok(reports[0].message.includes(pushError.message));

    const belongsToPush = (message) => message.params?._meta?.[subscriptionKey] === request.id;
    await wire.received.waitFor((message) => belongsToPush(message) &&
      message.method === "notifications/events/heartbeat");
    const frames = wire.received.values.filter(belongsToPush);
    assert.deepEqual(frames.slice(0, 4).map((message) => message.method), [
      "notifications/events/active", "notifications/events/error",
      "notifications/events/event", "notifications/events/heartbeat",
    ]);
    const [active, error, event, heartbeat] = frames;
    assert.deepEqual(active.params, {
      cursor: "before", truncated: true, heartbeatMs: 30_000, _meta: { [subscriptionKey]: request.id },
    });
    assert.deepEqual(error.params.error, pushError);
    assert.equal(event.params.cursor, "after");
    assert.equal(heartbeat.params.cursor, "caught-up");
    assert.deepEqual(wire.sent.filter((message) => message.method === "events/stream"), [request]);
  } finally {
    await push.cancel();
  }

  const close = await fixtureOutput.closed.waitFor((value) => value.id === request.id, 10_000);
  assert.equal(close.reason, name === "stdio" ? "cancelled" : "disconnected");

  const liveGaps = [];
  const liveStart = wire.received.values.length;
  const replacement = await events.subscribe({
    ...options, cursor: null, onGap: (cursor) => liveGaps.push(cursor),
  });
  const replacementRequest = wire.sent.findLast((message) => message.method === "events/stream");
  let quotaRequest;
  try {
    assert.ok(replacementRequest);
    assert.notEqual(replacementRequest.id, request.id);
    assert.equal(replacementRequest.params.cursor ?? null, null);
    const belongsToReplacement = (message) => message.params?._meta?.[subscriptionKey] === replacementRequest.id;
    const iterator = replacement[Symbol.asyncIterator]();
    const { value } = await within(iterator.next(), 5_000);
    assert.equal(value.eventId, "live");
    assert.equal(value.cursor, "live-after");
    const { value: resumed } = await within(iterator.next(), 5_000);
    assert.equal(resumed.eventId, "resumed");
    assert.equal(resumed.cursor, "after-resume");
    assert.deepEqual(resumed.data, { region });
    assert.deepEqual(liveGaps, ["after-gap"]);
    await wire.received.waitFor((message) =>
      belongsToReplacement(message) && message.method === "notifications/events/heartbeat");
    const frames = wire.received.values.filter(belongsToReplacement);
    assert.deepEqual(frames.slice(0, 6).map((message) => message.method), [
      "notifications/events/active", "notifications/events/error",
      "notifications/events/event", "notifications/events/active",
      "notifications/events/event", "notifications/events/heartbeat",
    ]);
    const [active, error, event, gap, resumedEvent, heartbeat] = frames;
    const _meta = { [subscriptionKey]: replacementRequest.id };
    assert.deepEqual(active.params, { cursor: "caught-up", truncated: false, heartbeatMs: 30_000, _meta });
    assert.deepEqual(error.params.error, pushError);
    assert.equal(event.params.eventId, value.eventId);
    assert.deepEqual(gap.params, { cursor: "after-gap", truncated: true, heartbeatMs: 30_000, _meta });
    assert.equal(resumedEvent.params.eventId, resumed.eventId);
    assert.equal(heartbeat.params.cursor, resumed.cursor);

    const updatedCatalog = await within(events.list(), 5_000);
    const additions = updatedCatalog.events.filter((descriptor) => descriptor.name === addedType);
    assert.deepEqual(additions.map((descriptor) => descriptor.delivery), [["poll"]]);
    assert.deepEqual(updatedCatalog.events.filter((descriptor) => descriptor.name !== addedType), catalog.events);

    const continuedResult = await within(client.callTool({ name: "catalog_continue", arguments: {} }), 5_000);
    assert.equal(Boolean(continuedResult.isError), false);
    const { value: continued } = await within(iterator.next(), 5_000);
    assert.equal(continued.eventId, "catalog-continued");
    assert.equal(continued.cursor, "after-catalog");
    const continuedEvent = await wire.received.waitFor((message) =>
      belongsToReplacement(message) && message.method === "notifications/events/event" &&
      message.params.eventId === continued.eventId);
    assert.equal(continuedEvent.params.cursor, continued.cursor);
    const liveHeartbeat = await wire.received.waitFor((message) =>
      belongsToReplacement(message) && message.method === "notifications/events/heartbeat" &&
      message.params.cursor === continued.cursor);
    assert.ok(wire.received.values.indexOf(liveHeartbeat) > wire.received.values.indexOf(continuedEvent));

    await assert.rejects(events.subscribe({ ...options, arguments: { region: "over-quota" } }),
      (error) => error.kind === "resourceExhausted");
    quotaRequest = wire.sent.find((message) => message.method === "events/stream" &&
      message.params.arguments?.region === "over-quota");
    assert.ok(quotaRequest);

    if (http) {
      for (const [method, eventName] of [
        ["events/poll", pollEvent], ["events/poll", "live.changed"], ["events/stream", "counter.changed"],
      ]) {
        const exchange = http.exchanges.find((candidate) =>
          candidate.body.method === method && candidate.body.params.name === eventName);
        assert.ok(exchange);
        if (eventName === pollEvent) {
          const nameHeader = `=?base64?${Buffer.from(pollEvent).toString("base64")}?=`;
          assert.equal(exchange.headers.get("mcp-name"), nameHeader);
          await verifyRefusal(http.endpoint, exchange, {
            header: "mcp-name", mirror: `=?base64?${Buffer.from("réseau.changed").toString("base64")}?=`,
            code: -32020, status: 400, message: "mcp-name does not match the request body",
          });
        } else {
          assert.equal(exchange.headers.get("mcp-name"), eventName);
        }
        assert.equal(exchange.headers.get("mcp-param-region"), expectedHeader);
        assert.equal(exchange.body.params.arguments.region, region);
      }

      const exchange = http.exchanges.find((candidate) => candidate.body.id === request.id);
      assert.ok(exchange);
      await verifyRefusal(http.endpoint, exchange, { mirror: "mismatched", code: -32020, status: 400 });
      await verifyRefusal(http.endpoint, exchange, { mirror: "denied", argument: "denied", code: -32024 });
    }

    const liveFrames = wire.received.values.slice(liveStart);
    assert.deepEqual(liveFrames.filter((message) => message.method === "notifications/events/active"), [active, gap]);
    assert.deepEqual(liveFrames.filter((message) => belongsToReplacement(message) &&
      message.method === "notifications/events/error"), [error]);
    assert.equal(liveFrames.some((message) => belongsToReplacement(message) &&
      message.method === "notifications/events/terminated"), false);
    assert.deepEqual(liveGaps, ["after-gap"]);
    assert.deepEqual(reports.map((error) => error.cause?.code), [pushError.code, pushError.code]);
  } finally {
    await replacement.cancel();
  }
  const replacementClose = await fixtureOutput.closed.waitFor((value) => value.id === replacementRequest.id, 10_000);
  assert.equal(replacementClose.reason, name === "stdio" ? "cancelled" : "disconnected");
  assert.deepEqual(wire.sent.filter((message) => message.method === "events/stream"),
    [request, replacementRequest, quotaRequest]);
  await verifyCursorlessPush(events, wire, fixtureOutput);
  await verifyRemovedPush(client, events, wire, fixtureOutput);
  if (name === "plug") await verifyPlugSubscriptionCapacity(client, events, wire, fixtureOutput, http.exchanges);

  return {
    transport: name, poll: "polled", pollGap: pollGaps[0], stalePollWaitMs,
    push: "pushed", gap: gaps[0], heartbeat: "caught-up",
    livePoll: ["live-1", "live-2"], livePollWaitMs, emptyPollPages: true, cursorlessPollDedup: true,
    ...(omitLivePollCursor && { omittedPollCursor: true }),
    livePushCursor: "live-after", livePushGap: liveGaps[0],
    addedType,
    cursorlessPush: true, cancellation: close.reason, quota: "resourceExhausted", removedType: "notFound",
    ...(name === "plug" && { mixedSubscriptionQuota: true, catalogNotificationRefresh: true }),
    mirroredHeaders: Boolean(http),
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

async function withHttpFixture(args, check) {
  const child = spawn(elixir, [fixture, ...args], { cwd: project, env, stdio: ["pipe", "pipe", "pipe"] });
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
      return await check(endpoint, output, child, lines);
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

async function http(name) {
  const exchanges = [];
  const timeline = [];
  const result = await withHttpFixture([`--${name}`], (endpoint, output) => {
    const transport = new StreamableHTTPClientTransport(endpoint, {
      fetch: async (input, init) => {
        const request = new Request(input, init);
        if (["events/poll", "events/stream", "subscriptions/listen"].includes(request.headers.get("mcp-method"))) {
          const body = await request.clone().json();
          const exchange = { headers: new Headers(request.headers), body, signal: request.signal };
          exchanges.push(exchange);
          if (body.method === "events/stream" && body.params.name === retiringType) {
            request.signal.addEventListener("abort", () => timeline.push(retiringHttpAbort), { once: true });
          }
          const response = await fetch(input, init);
          exchange.status = response.status;
          exchange.contentType = response.headers.get("content-type");
          if (name === "http" && body.method === "events/poll" &&
              body.params.name === "live.changed" && body.params.arguments?.region === region) {
            return omitPollCursor(response);
          }
          if (body.method === "subscriptions/listen" && /^text\/event-stream\b/u.test(exchange.contentType)) {
            exchange.sse = "";
            const decoder = new TextDecoder();
            const observed = response.body.pipeThrough(new TransformStream({
              transform(chunk, controller) {
                exchange.sse += decoder.decode(chunk, { stream: true });
                controller.enqueue(chunk);
              },
            }));
            return new Response(observed, response);
          }
          return response;
        }
        return fetch(input, init);
      },
    });

    return exercise(transport, name, output, { endpoint, exchanges, timeline });
  });

  // A fresh fixture lets a raw reader verify EOF on the retiring stream after the SDK closes its reader.
  const retirement = exchanges.find(({ body }) => body.method === "events/stream" &&
    body.params.name === retiringType);
  assert.ok(retirement);
  await withHttpFixture([`--${name}`], async (endpoint) => {
    const response = await fetch(endpoint, {
      method: "POST", headers: retirement.headers, body: JSON.stringify(retirement.body),
      signal: AbortSignal.timeout(10_000),
    });
    assert.equal(response.status, 200);
    assert.match(response.headers.get("content-type"), /^text\/event-stream\b/);
    verifyTerminatedFrames(sseFrames(await response.text()), retirement.body.id);
  });
  return result;
}

async function concurrentPush(transportName) {
  return withHttpFixture([`--concurrent-push-${transportName}`], async (endpoint, output) => {
    const exchanges = new Map();
    const transport = new StreamableHTTPClientTransport(endpoint, {
      fetch: async (input, init) => {
        const request = new Request(input, init);
        const method = request.headers.get("mcp-method");
        if (!["events/stream", "subscriptions/listen"].includes(method)) return fetch(request);

        const { id } = await request.clone().json();
        const exchange = { frames: observe(), observer: new AbortController() };
        exchanges.set(id, exchange);
        request.signal.addEventListener("abort", () => { exchange.abortedAt = performance.now(); }, { once: true });
        const response = await fetch(request);
        const ended = () => { exchange.endedAt ??= performance.now(); };
        if (!response.body) {
          ended();
          return response;
        }

        const [clientBody, observerBody] = response.body.tee();
        // Drain this branch independently so SDK backpressure cannot hide early EOF.
        let pending = "";
        let skipLf = false;
        const records = new WritableStream({
          write(chunk) {
            if (!chunk) return;
            const input = skipLf && chunk.startsWith("\n") ? chunk.slice(1) : chunk;
            skipLf = chunk.endsWith("\r");
            pending += input.replace(/\r\n?/gu, "\n");
            let boundary;
            while ((boundary = pending.indexOf("\n\n")) >= 0) {
              const end = boundary + 2;
              for (const message of sseFrames(pending.slice(0, end))) exchange.frames.record(message);
              pending = pending.slice(end);
            }
          },
        });
        void observerBody.pipeThrough(new TextDecoderStream())
          .pipeTo(records, { signal: exchange.observer.signal }).then(ended, ended);
        return new Response(clientBody, response);
      },
    });
    const events = new EventsClientExtension();
    const client = new Client({ name: "snodo-concurrent-push-check", version: "1.0.0" }, {
      extensions: [events], versionNegotiation: { mode: { pin: protocol } },
    });
    const pushes = [];
    const requestIds = [];
    const streams = (wire) => wire.sent.filter((message) => message.method === "events/stream");
    const options = { name: cursorlessType, delivery: "push", arguments: { region: "Push routing region" } };

    return withCleanup(async () => {
      await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
      const wire = observeTraffic(transport);
      const capacity = 3;

      await withCleanup(async () => {
        for (let index = 0; index < capacity; index++) {
          const push = await within(events.subscribe(options), 5_000);
          pushes.push(push);
          const request = streams(wire)[index];
          assert.ok(request);
          await wire.received.waitFor((message) =>
            message.method === "notifications/events/active" &&
            message.params._meta[subscriptionKey] === request.id, 5_000);
          requestIds.push(request.id);

          const { value } = await within(push[Symbol.asyncIterator]().next(), 5_000);
          assert.equal(value.eventId, `live:${request.id}`);
        }

        const beforeCatalog = wire.sent.length;
        const catalog = await within(events.list(), 5_000);
        assert.ok(catalog.events.some(({ name }) => name === cursorlessType));
        assert.equal(wire.sent.slice(beforeCatalog).filter(({ method }) => method === "events/list").length, 1);

        await verifyPushResponseRouting(client, wire, exchanges, requestIds);
        assert.ok(!wire.received.values.some(({ id }) => requestIds.includes(id)),
          "expected all three responses to stay open before cancellation");
        assert.ok(!output.closed.values.some(({ id }) => requestIds.includes(id)),
          "expected all three sources to stay open before cancellation");
        for (const id of requestIds) {
          const exchange = exchanges.get(id);
          assert.ok(exchange && exchange.abortedAt === undefined && exchange.endedAt === undefined,
            `expected HTTP stream ${id} to stay open before cancellation`);
          for (const message of exchange.frames.values) {
            assert.ok(message?.jsonrpc === "2.0" &&
              !Object.hasOwn(message, "id") && pushNotificationMethods.has(message.method),
              `unexpected push message ${message?.method ?? "without a method"} on response ${id}`);
            assert.equal(message.params._meta[subscriptionKey], id, `unexpected subscription ID on response ${id}`);
          }
        }
      }, async () => {
        const cancellingAt = performance.now();
        await Promise.all(pushes.map((push) => push.cancel()));
        for (const id of requestIds) {
          const exchange = exchanges.get(id);
          assert.ok(exchange?.abortedAt >= cancellingAt &&
            (exchange.endedAt === undefined || exchange.endedAt >= exchange.abortedAt),
            `expected cancellation to abort HTTP stream ${id}`);
          const closure = await output.closed.waitFor((message) => message.id === id);
          assert.equal(closure.reason, "disconnected");
        }
      });

      assert.equal(new Set(requestIds).size, capacity);
      assert.deepEqual(streams(wire).map(({ id }) => id), requestIds);
      return { transport: transportName, concurrentStreams: requestIds.length, toolNoticesOnListener: 1 };
    }, async () => {
      try {
        await client.close();
      } finally {
        for (const { observer } of exchanges.values()) observer.abort();
      }
    });
  });
}

async function verifyPushResponseRouting(client, wire, exchanges, pushIds) {
  const listener = await client.listen({ toolsListChanged: true }, { timeout: 5_000 });
  await withCleanup(async () => {
    const request = wire.sent.findLast(({ method }) => method === "subscriptions/listen");
    assert.ok(request);
    await wire.received.waitFor((message) =>
      message.method === "notifications/subscriptions/acknowledged" &&
      message.params._meta[subscriptionKey] === request.id, 5_000);
    const listenerFrames = exchanges.get(request.id).frames;
    const method = "notifications/tools/list_changed";
    const match = (message) => message?.method === method;
    const result = await within(client.callTool({ name: "publish_tools_list_changed", arguments: {} }), 5_000);
    assert.deepEqual(result.content, [{ type: "text", text: "published" }]);

    const notice = await listenerFrames.waitFor(match, 5_000);
    assert.equal(notice.jsonrpc, "2.0");
    assert.equal(Object.hasOwn(notice, "id"), false);
    assert.equal(notice.params._meta[subscriptionKey], request.id);

    await Promise.all(pushIds.map((id) =>
      exchanges.get(id).frames.waitFor((message) =>
        message?.method === "notifications/events/event" &&
        message.params.eventId === `after-tools-change:${id}` &&
        message.params._meta[subscriptionKey] === id, 5_000)));

    assert.equal(listenerFrames.values.filter(match).length, 1);
  }, () => listener.close());
}

async function omitPollCursor(response) {
  const reply = await response.clone().json();
  if (reply.result?.events?.[0]?.eventId !== "live-1") return response;

  // Snodo emits an explicit null. Model a peer that leaves the field out.
  assert.equal(reply.result.cursor, null);
  delete reply.result.cursor;
  const headers = new Headers(response.headers);
  headers.delete("content-length");
  headers.delete("content-encoding");
  return new Response(Buffer.from(JSON.stringify(reply)), { status: response.status, headers });
}

function sseFrames(text) {
  const records = text.replace(/\r\n?/gu, "\n").split("\n\n");
  records.pop(); // SSE dispatches only records followed by a blank line.
  return records.flatMap((frame) => {
    const data = frame.split("\n")
      .filter((line) => line.startsWith("data:"))
      .map((line) => line.slice(5).replace(/^ /u, ""))
      .join("\n");
    return data ? [JSON.parse(data)] : [];
  });
}

function silencePushAfterHeartbeat(response, silence, heartbeatCursor, signal) {
  assert.match(response.headers.get("content-type"), /^text\/event-stream\b/);
  const reader = response.body.getReader();
  const cancelReader = (reason) => {
    signal.removeEventListener("abort", abortReader);
    return reader.cancel(reason);
  };
  // The wrapper owns the upstream reader, so abort must cancel that read too.
  const abortReader = () => {
    silence.cancelledAt ??= performance.now();
    void cancelReader(signal.reason).catch(() => {});
  };
  if (signal.aborted) abortReader();
  else signal.addEventListener("abort", abortReader, { once: true });

  const observed = new ReadableStream({
    async pull(controller) {
      try {
        const { done, value } = await reader.read();
        if (done) {
          signal.removeEventListener("abort", abortReader);
          silence.endedAt = performance.now();
          controller.close();
        } else {
          controller.enqueue(value);
        }
      } catch (error) {
        signal.removeEventListener("abort", abortReader);
        silence.endedAt = performance.now();
        controller.error(error);
      }
    },
    cancel: cancelReader,
  });
  let pending = "";
  const frames = new TransformStream({
    transform(chunk, controller) {
      if (silence.mutedAt !== undefined) return;

      pending += chunk;
      let boundary;
      while ((boundary = /\r?\n\r?\n/u.exec(pending))) {
        const end = boundary.index + boundary[0].length;
        const frame = pending.slice(0, end);
        pending = pending.slice(end);
        const [message] = sseFrames(frame);
        const heartbeat = message?.method === "notifications/events/heartbeat";
        if (heartbeat && message.params.cursor === heartbeatCursor) {
          silence.mutedAt = performance.now();
          pending = "";
        }
        controller.enqueue(frame);
      }
    },
  });
  const muted = observed.pipeThrough(new TextDecoderStream())
    .pipeThrough(frames).pipeThrough(new TextEncoderStream()).getReader();
  const body = new ReadableStream({
    async pull(controller) {
      const { done, value } = await muted.read();
      if (done) controller.close();
      else controller.enqueue(value);
    },
    cancel(reason) {
      silence.cancelledAt ??= performance.now();
      return muted.cancel(reason);
    },
  });
  return new Response(body, response);
}

async function verifySilentPush(events, wire, fixtureOutput, silence, scenario) {
  const { name, arguments: args, startCursor, heartbeatCursor } = scenario;
  const cursorless = startCursor === null;
  const gaps = [];
  const push = await events.subscribe({
    name, delivery: "push", arguments: args, cursor: startCursor,
    onGap: (cursor) => {
      const gap = { cursor };
      gaps.push(gap);
      wire.timeline.push(gap);
    },
  });
  const first = wire.sent.find((message) => message.method === "events/stream");
  let reopenedId;
  const { checkpoint, reopened, resumedFrame, resumedFrom, silenceMs } = await withCleanup(async () => {
    assert.ok(first);
    const iterator = push[Symbol.asyncIterator]();
    const { value: initial } = await within(iterator.next(), 4_000);
    assert.deepEqual([initial.eventId, initial.cursor],
      cursorless ? [`live:${first.id}`, null] : ["before-silence", "after-event"]);

    const active = await wire.received.waitFor((message) =>
      message.method === "notifications/events/active" && message.params._meta[subscriptionKey] === first.id);
    assert.equal(active.params.heartbeatMs, 1_000);
    const checkpoint = await wire.received.waitFor((message) =>
      message.method === "notifications/events/heartbeat" &&
      message.params._meta[subscriptionKey] === first.id && message.params.cursor === heartbeatCursor);
    // A reconstructed Request can lose its abort signal after collection.
    globalThis.gc?.();
    const reopened = await wire.received.waitFor((message) =>
      message.method === "notifications/events/active" && message.params._meta[subscriptionKey] !== first.id, 9_000);
    reopenedId = reopened.params._meta[subscriptionKey];

    const requests = silence.requests;
    assert.deepEqual(requests.map(({ id }) => id), [first.id, reopenedId]);
    assert.ok(requests.every(({ params }) => Object.hasOwn(params, "cursor")),
      "expected explicit cursors in both HTTP requests");
    assert.deepEqual(requests.map(({ params }) => params.cursor), [startCursor, heartbeatCursor]);
    assert.deepEqual(requests.map(({ params }) => [params.name, params.arguments]), [[name, args], [name, args]]);
    const checkpointAt = wire.times.get(checkpoint);
    assert.ok(silence.mutedAt <= checkpointAt,
      "expected to start muting with the last heartbeat delivered to the SDK");
    assert.ok(silence.cancelledAt >= checkpointAt,
      "expected the SDK to cancel the first stream after silence started");
    assert.ok(silence.endedAt === undefined || silence.endedAt >= silence.cancelledAt,
      "expected the upstream body to stay open until the SDK cancelled it");
    const silentMs = silence.cancelledAt - checkpointAt;
    const watchdogMs = 3 * active.params.heartbeatMs;
    assert.ok(silentMs >= watchdogMs - 100 && silentMs <= watchdogMs + 800,
      `SDK closed the silent stream after ${Math.round(silentMs)}ms`);
    await fixtureOutput.closed.waitFor(({ id }) => id === first.id);

    const { value: resumed } = await within(iterator.next(), 4_000);
    assert.deepEqual([resumed.eventId, resumed.cursor],
      cursorless ? [`live:${reopenedId}`, null] : ["after-silence", "after-resume"]);
    assert.deepEqual(resumed.data, args);
    const resumedFrame = await wire.received.waitFor((message) =>
      message.method === "notifications/events/event" && message.params.eventId === resumed.eventId);
    assert.equal(resumedFrame.params._meta[subscriptionKey], reopenedId);
    await wire.received.waitFor((message) =>
      message.method === "notifications/events/heartbeat" && message.params._meta[subscriptionKey] === reopenedId);
    return { checkpoint, reopened, resumedFrame, resumedFrom: requests[1].params.cursor, silenceMs: Math.round(silentMs) };
  }, async () => {
    await push.cancel();
    if (reopenedId !== undefined) {
      await fixtureOutput.closed.waitFor(({ id }) => id === reopenedId);
    }
  });
  const firstFrames = wire.received.values.filter((message) =>
    pushNotificationMethods.has(message.method) && message.params?._meta?.[subscriptionKey] === first.id);
  assert.equal(firstFrames.at(-1), checkpoint,
    "expected the checkpoint to be the last notification from the first stream");
  assert.equal(silence.requests.length, 2);
  assert.equal(wire.sent.filter((message) => message.method === "events/stream").length, 2);
  const gapCursors = gaps.map(({ cursor }) => cursor);
  assert.deepEqual(gapCursors, cursorless ? [null] : []);
  const recovery = [reopened, ...gaps, resumedFrame];
  assert.deepEqual(wire.timeline.filter((frame) => recovery.includes(frame)), recovery);
  return { resumedFrom, silenceMs, gapCursors };
}

async function silentPush(scenario) {
  return withHttpFixture(["--silent-push-http"], async (endpoint, output) => {
    const silence = { requests: [] };
    let streams = 0;
    const transport = new StreamableHTTPClientTransport(endpoint, {
      fetch: async (input, init) => {
        const headers = new Headers(init.headers);
        if (headers.get("mcp-method") !== "events/stream") return fetch(input, init);

        // The pinned SDK does not expose a heartbeat hint. Ask the real server for a short grant.
        const body = JSON.parse(init.body);
        silence.requests.push(body);
        const params = { ...body.params, heartbeatMs: 1_000 };
        headers.delete("content-length");
        const first = ++streams === 1;
        // Keep the SDK's Fetch signal attached to the request and the wrapped response.
        const response = await fetch(input, {
          ...init, headers, body: JSON.stringify({ ...body, params }),
        });
        return first ? silencePushAfterHeartbeat(response, silence, scenario.heartbeatCursor, init.signal) : response;
      },
    });
    const events = new EventsClientExtension();
    const client = new Client({ name: "snodo-silent-push-check", version: "1.0.0" }, {
      extensions: [events], versionNegotiation: { mode: { pin: protocol } },
    });
    return withCleanup(async () => {
      await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
      return within(verifySilentPush(events, observeTraffic(transport), output, silence, scenario), 20_000);
    }, () => client.close());
  });
}

async function withWebhookReceiver(check, acknowledgement, reject = () => false) {
  const callback = "https://receiver.example.invalid/events";
  const events = new EventsClientExtension({ webhook: { url: callback } });
  const receive = events.createWebhookHandler();

  const receiver = createServer(async (incoming, outgoing) => {
    if (incoming.method !== "POST" || incoming.url !== "/events") {
      outgoing.writeHead(404).end();
      return;
    }

    if (reject(incoming.headers)) {
      incoming.resume();
      outgoing.writeHead(503).end();
      return;
    }

    try {
      const response = await receive(new Request(callback, {
        method: incoming.method, headers: incoming.headers,
        body: Readable.toWeb(incoming), duplex: "half",
      }));
      const bytes = Buffer.from(await response.arrayBuffer());
      if (response.ok) await acknowledgement;
      outgoing.writeHead(response.status).end(bytes);
    } catch (error) {
      process.stderr.write(`Webhook receiver fixture failed: ${error.message}\n`);
      outgoing.writeHead(500).end();
    }
  });
  receiver.listen(0, "127.0.0.1");
  await once(receiver, "listening");

  return withCleanup(() => check(events, String(receiver.address().port)), async () => {
    const closed = once(receiver, "close");
    receiver.close();
    receiver.closeAllConnections();
    await closed;
  });
}

async function webhookRoutes(cursorless = false) {
  let releaseAcknowledgement;
  const acknowledgement = new Promise((resolve) => { releaseAcknowledgement = resolve; });
  let recordGapRefresh;
  const firstGapRefresh = new Promise((resolve) => { recordGapRefresh = resolve; });
  let releaseGapRefresh;
  const gapCheckpoint = new Promise((resolve) => { releaseGapRefresh = resolve; });
  let activeSubscription;
  let phase = "initial";
  const checkpointReached = () => { phase = "pending"; };
  const gapReceived = () => { phase = "gap-reported"; };
  const acknowledge = () => {
    phase = "acknowledged";
    releaseAcknowledgement();
  };

  const mode = cursorless ? "--webhook-cursorless" : "--webhook-routes";
  return withWebhookReceiver((events, port) => {
    return withHttpFixture([mode, port], async (endpoint, _output, child, lines) => {
      const exchanges = observe();
      const transport = new StreamableHTTPClientTransport(endpoint, {
        fetch: async (input, init) => {
          const request = new Request(input, init);
          const method = request.headers.get("mcp-method");
          const sentPhase = phase;
          const subscriptionRequest = method === "events/subscribe" || method === "events/unsubscribe";
          const sentParams = subscriptionRequest ? (await request.clone().json()).params : undefined;
          if (method === "events/subscribe" && sentPhase === "gap-reported") {
            recordGapRefresh(sentParams?.cursor);
            await gapCheckpoint;
          }
          const sentAt = Date.now();
          const response = await fetch(input, init);
          if (subscriptionRequest) {
            exchanges.record({
              method, sentPhase, receivedPhase: phase, name: request.headers.get("mcp-name"),
              region: request.headers.get("mcp-param-region"),
              statusBeforeReply: activeSubscription?.deliveryStatus,
              sentAt, sentParams, status: response.status, body: await response.clone().json(),
            });
          }
          return response;
        },
      });
      const client = new Client({ name: "snodo-webhook-routes-check", version: "1.0.0" }, {
        extensions: [events], versionNegotiation: { mode: { pin: protocol } },
      });

      return withCleanup(async () => {
        await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
        if (cursorless) {
          return verifyCursorlessWebhook(events, exchanges, child.stdin, acknowledge);
        }
        return within(
          verifyWebhookRoutes(events, exchanges, child.stdin, lines, {
            checkpointReached, acknowledge, gapReceived, firstGapRefresh, releaseGapRefresh,
            observeSubscription: (subscription) => { activeSubscription = subscription; },
          }), 20_000,
        );
      }, () => {
        acknowledge();
        releaseGapRefresh();
        return client.close();
      });
    });
  }, acknowledgement);
}

async function verifyCursorlessWebhook(events, exchanges, fixtureInput, acknowledge) {
  const name = "counter.changed";
  const subscription = await within(events.subscribe({
    name, delivery: "webhook", arguments: { region }, cursor: "before",
  }), 5_000);

  return withCleanup(async () => {
    const method = "events/subscribe";
    const initial = await exchanges.waitFor((item) => item.method === method);
    assert.equal(initial.sentParams.cursor, "before");
    assert.equal(initial.body.result.cursor, null);
    assert.equal(initial.body.result.truncated, false);
    assert.equal(subscription.cursor, null);

    const delivered = subscription[Symbol.asyncIterator]().next();
    fixtureInput.write("emit\n");
    const { value } = await within(delivered, 5_000);
    assert.equal(value.eventId, "webhook-event");
    assert.equal(value.cursor, null);
    assert.deepEqual(value.data, { region });

    acknowledge();
    const refreshed = await exchanges.waitFor((item) => {
      const status = item.body.result?.deliveryStatus;
      return item.method === method && item.sentPhase === "acknowledged" &&
        status?.active === true && Number.isFinite(Date.parse(status.lastDeliveryAt)) && status.lastError === null;
    }, 6_000);
    const subsequent = await exchanges.waitFor((item) =>
      item.method === method && item.sentAt > refreshed.sentAt, 5_000);
    assert.deepEqual(subscription.deliveryStatus, refreshed.body.result.deliveryStatus);

    const requests = exchanges.values.filter((item) => item.method === method);
    const renewals = requests.slice(1, requests.indexOf(subsequent) + 1);
    for (const [index, renewal] of renewals.entries()) {
      const priorGrant = requests[index].body.result;
      const priorDeadline = Date.parse(priorGrant.refreshBefore);
      assert.ok(renewal.sentAt < priorDeadline, "expected refresh before the prior grant expired");
      assert.equal(renewal.sentParams.cursor, null);
      assert.equal(renewal.sentParams.delivery.url, initial.sentParams.delivery.url);
      assert.deepEqual(renewal.sentParams.arguments, initial.sentParams.arguments);
      assert.equal(renewal.sentParams.name, name);
      assert.equal(renewal.body.result.id, initial.body.result.id);
      assert.equal(renewal.body.result.cursor, null);
      assert.equal(renewal.body.result.truncated, false);
      assert.ok(Date.parse(renewal.body.result.refreshBefore) > priorDeadline, "expected a later refresh deadline");
    }
    const supersededGrant = requests[requests.indexOf(refreshed) - 1].body.result;
    assert.ok(subsequent.sentAt >= Date.parse(supersededGrant.refreshBefore),
      "expected the next refresh to use the extended grant");

    return { transport: "http", event: value.eventId, refreshCursor: null };
  }, () => {
    acknowledge();
    return subscription.cancel();
  });
}

async function verifyWebhookRoutes(
  events, exchanges, fixtureInput, fixtureLines,
  { checkpointReached, acknowledge, gapReceived, firstGapRefresh, releaseGapRefresh, observeSubscription },
) {
  const name = "counter.changed";
  const gaps = observe();
  const listed = (await events.list()).events;
  assert.deepEqual(listed.map((event) => [event.name, event.delivery]), [[name, ["webhook"]]]);

  const subscription = await events.subscribe({
    name, delivery: "webhook", arguments: { region }, cursor: "before",
    onGap: (cursor) => {
      gapReceived();
      gaps.record(cursor);
    },
  });
  observeSubscription(subscription);
  const { continuation } = await withCleanup(async () => {
    assert.equal(subscription.deliveryMode, "webhook");
    assert.equal(subscription.cursor, "before");
    const initial = await exchanges.waitFor((item) => item.method === "events/subscribe");
    assert.equal(initial.body.result.cursor, "before");
    assert.equal(initial.body.result.deliveryStatus, undefined);

    const checkpoint = once(fixtureLines, "line", { signal: AbortSignal.timeout(4_000) })
      .then(([line]) => JSON.parse(line));
    const iterator = subscription[Symbol.asyncIterator]();
    const delivered = iterator.next();
    fixtureInput.write("emit\n");
    const [source, { value }] = await Promise.all([checkpoint, delivered]);
    assert.equal(source.webhook_checkpoint, "after");
    assert.equal(value.eventId, "webhook-event");
    assert.equal(value.cursor, "before");
    assert.deepEqual(value.data, { region });

    checkpointReached();
    const pending = await exchanges.waitFor((item) =>
      item.method === "events/subscribe" && item.sentPhase === "pending", 4_000);
    assert.equal(pending.body.result.id, initial.body.result.id);
    assert.equal(pending.body.result.cursor, "before");
    assert.deepEqual(pending.body.result.deliveryStatus, {
      active: true, lastDeliveryAt: null, lastError: null,
    });

    acknowledge();
    const refreshed = await exchanges.waitFor((item) =>
      item.method === "events/subscribe" && item.sentPhase === "acknowledged" &&
      item.body.result?.cursor === "after");
    assert.equal(refreshed.body.result.id, initial.body.result.id);
    assert.ok(Date.parse(refreshed.body.result.refreshBefore) > Date.parse(initial.body.result.refreshBefore));
    const status = refreshed.body.result.deliveryStatus;
    assert.equal(status.active, true);
    assert.ok(Number.isFinite(Date.parse(status.lastDeliveryAt)));
    assert.equal(status.lastError, null);

    // A fresh request means the SDK accepted the preceding refresh result.
    const known = new Set(exchanges.values);
    await exchanges.waitFor((item) => item.method === "events/subscribe" && !known.has(item));
    assert.deepEqual(subscription.deliveryStatus, status);

    for (const item of exchanges.values) {
      if (item.method === "events/subscribe" && item.receivedPhase !== "acknowledged") {
        assert.equal(item.body.result.id, initial.body.result.id);
        assert.equal(item.body.result.cursor, "before");
      }
    }

    fixtureInput.write("arm-gap\n");
    const armed = await exchanges.waitFor((item) =>
      item.method === "events/subscribe" && Date.parse(item.body.result?.refreshBefore) - Date.now() > 6_000);
    const acceptSignal = AbortSignal.timeout(4_000);
    while (subscription.deliveryStatus === armed.statusBeforeReply) {
      await delay(5, undefined, { signal: acceptSignal });
    }
    // The pinned SDK refreshes at 75% of the eight-second grant. Deliver
    // the gap inside that window with the last refresh already applied.
    const gapTimeout = Math.max(1, Math.min(4_000, Date.parse(armed.body.result.refreshBefore) - Date.now() - 2_000));
    const gapAcknowledged = once(fixtureLines, "line", { signal: AbortSignal.timeout(gapTimeout) })
      .then(([line]) => JSON.parse(line));
    const gapReported = gaps.waitFor((cursor) => cursor === "after-gap", gapTimeout).catch((error) => {
      throw new Error("Webhook gap was not reported through onGap", { cause: error });
    });
    fixtureInput.write("gap\n");
    const [gapReply] = await Promise.all([gapAcknowledged, gapReported]);
    assert.deepEqual(gapReply, { webhook_gap: "after-gap" });
    assert.deepEqual(gaps.values, ["after-gap"]);

    // Inspect both cursors before the server can reply with the new checkpoint.
    assert.equal(await within(firstGapRefresh, 8_000), "after-gap");
    // The public cursor stays behind while the consumer holds the first event.
    assert.equal(subscription.cursor, "before");
    const continuation = iterator.next();
    // Observe both outcomes while the fixture releases the held refresh.
    continuation.catch(() => {});
    assert.equal(subscription.cursor, "after-gap");

    const gapCheckpoint = once(fixtureLines, "line", { signal: AbortSignal.timeout(4_000) })
      .then(([line]) => JSON.parse(line));
    fixtureInput.write("checkpoint\n");
    assert.deepEqual(await gapCheckpoint, { webhook_checkpoint: "after-gap" });
    releaseGapRefresh();

    const afterGap = await exchanges.waitFor((item) =>
      item.method === "events/subscribe" && item.sentPhase === "gap-reported");
    assert.equal(afterGap.sentParams.cursor, "after-gap");
    assert.equal(afterGap.body.result.id, initial.body.result.id);
    assert.equal(afterGap.body.result.cursor, "after-gap");
    assert.equal(afterGap.body.result.truncated, false);
    return { continuation };
  }, () => {
    acknowledge();
    releaseGapRefresh();
    return subscription.cancel();
  });

  assert.equal((await within(continuation, 4_000)).done, true);
  const removed = await exchanges.waitFor((item) => item.method === "events/unsubscribe");
  assert.ok(removed.body.result);
  for (const exchange of exchanges.values) {
    assert.equal(exchange.status, 200);
    assert.equal(exchange.name, name);
    assert.equal(exchange.region, expectedHeader);
  }

  return { transport: "http", event: "webhook-event", pendingCursor: "before", refreshCursor: "after", gapCursor: "after-gap", deliveryStatus: true, unsubscribed: true };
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

async function webhookRemoval(kind = "refresh") {
  const fixtures = {
    refresh: "--webhook-routes",
    retirement: "--webhook-termination",
    retry: "--webhook-retirement-retry",
  };
  const mode = fixtures[kind];
  const proactive = kind !== "refresh";
  const retry = kind === "retry";
  const attempts = [];
  const rejectInitialTermination = (headers) => {
    const id = headers["webhook-id"];
    if (!retry || !id?.startsWith("msg_terminated_")) return false;
    attempts.push({ id, timestamp: Number(headers["webhook-timestamp"]) });
    return attempts.length === 1;
  };
  return withWebhookReceiver((events, port) =>
    withHttpFixture([mode, port], async (endpoint, _output, child, lines) => {
      const exchanges = [];
      let subscriptions = 0;
      const transport = new StreamableHTTPClientTransport(endpoint, {
        fetch: async (input, init) => {
          const request = new Request(input, init);
          const method = request.headers.get("mcp-method");
          if (!["events/list", "events/subscribe", "events/unsubscribe"].includes(method)) {
            return fetch(input, init);
          }
          const exchange = { method };
          exchanges.push(exchange);
          if (method === "events/subscribe") {
            const { name, arguments: args, cursor, delivery: { url } } = (await request.json()).params;
            exchange.event = { name, arguments: args, cursor, url };
            if (!proactive && ++subscriptions === 2) {
              const hidden = once(lines, "line", { signal: AbortSignal.timeout(4_000) });
              child.stdin.write("hide-event\n");
              const [line] = await hidden;
              assert.deepEqual(JSON.parse(line), { webhook_catalog: "hidden" });
            }
          }
          const response = await fetch(input, init);
          exchange.status = response.status;
          exchange.body = await response.clone().json();
          return response;
        },
      });
      const client = new Client({ name: "snodo-webhook-removal-check", version: "1.0.0" }, {
        extensions: [events], versionNegotiation: { mode: { pin: protocol } },
      });
      const options = {
        name: "counter.changed", delivery: "webhook", arguments: { region }, cursor: "before",
      };

      return withCleanup(async () => {
        await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
        const subscription = await within(events.subscribe(options), 5_000);
        await withCleanup(async () => {
          assert.equal(subscription.deliveryMode, "webhook");
          const ended = assert.rejects(within(subscription[Symbol.asyncIterator]().next(), retry ? 12_000 : 8_000),
            (error) => error.kind === "notFound" && error.data?.kind === "event");
          if (proactive) {
            const retired = once(lines, "line", { signal: AbortSignal.timeout(4_000) })
              .then(([line]) => JSON.parse(line));
            child.stdin.write("retire-event\n");
            const [notice] = await Promise.all([retired, ended]);
            const grant = exchanges[1].body.result;
            assert.deepEqual(notice, { webhook_terminated: grant.id });
            if (retry) {
              assert.equal(attempts.length, 2);
              assert.equal(attempts[0].id, attempts[1].id);
              assert.ok(attempts[1].timestamp > attempts[0].timestamp);
            } else {
              const deadline = Date.parse(grant.refreshBefore);
              assert.ok(Number.isFinite(deadline));
              await delay(Math.max(0, deadline - Date.now()));
            }
            assert.equal(exchanges.filter(({ method }) => method === "events/subscribe").length, 1);
          } else {
            await ended;
          }
        }, () => subscription.cancel());

        assert.deepEqual(exchanges.map(({ method }) => method), proactive
          ? ["events/list", "events/subscribe", "events/list"]
          : ["events/list", "events/subscribe", "events/subscribe", "events/list"]);
        const [initialCatalog, opened, refused] = exchanges;
        assert.ok(initialCatalog.body.result.events.some(({ name }) => name === options.name));
        assert.equal(opened.status, 200);
        assert.equal(opened.body.result.cursor, options.cursor);
        assert.deepEqual(exchanges.at(-1).body.result.events, []);
        if (proactive) return {
          transport: "http", terminated: "notFound", relisted: true,
          ...(retry ? { attempts: attempts.length } : {}),
        };

        assert.deepEqual(refused.event, {
          name: options.name, arguments: options.arguments, cursor: options.cursor, url: opened.event.url,
        });
        assert.equal(refused.status, 200);
        assert.equal(refused.body.error.code, -32023);
        assert.deepEqual(refused.body.error.data, { kind: "event" });
        return { transport: "http", refresh: "notFound", relisted: true };
      }, () => client.close());
    }), undefined, rejectInitialTermination);
}

async function webhookTermination() {
  return withWebhookReceiver((events, port) =>
    withHttpFixture(["--webhook-termination", port], async (endpoint, _output, child, lines) => {
      const exchanges = [];
      const transport = new StreamableHTTPClientTransport(endpoint, {
        fetch: async (input, init) => {
          const request = new Request(input, init);
          const method = request.headers.get("mcp-method");
          if (method !== "events/subscribe" && method !== "events/unsubscribe") {
            return fetch(input, init);
          }
          const exchange = { method };
          exchanges.push(exchange);
          const response = await fetch(input, init);
          exchange.body = await response.clone().json();
          return response;
        },
      });
      const client = new Client({ name: "snodo-webhook-termination-check", version: "1.0.0" }, {
        extensions: [events], versionNegotiation: { mode: { pin: protocol } },
      });
      const options = {
        name: "counter.changed", delivery: "webhook", arguments: { region }, cursor: "before",
      };

      return withCleanup(async () => {
        await client.connect(transport, { signal: AbortSignal.timeout(10_000) });
        const subscription = await within(events.subscribe(options), 5_000);
        await withCleanup(async () => {
          assert.equal(subscription.deliveryMode, "webhook");
          const { id, refreshBefore } = exchanges[0].body.result;
          const refreshDeadline = Date.parse(refreshBefore);
          assert.ok(Number.isFinite(refreshDeadline));
          const removed = once(lines, "line", { signal: AbortSignal.timeout(4_000) })
            .then(([line]) => JSON.parse(line));
          const ended = assert.rejects(within(subscription[Symbol.asyncIterator]().next(), 4_000),
            (error) => error.kind === "forbidden" && error.data?.reason === "fixture retired access");
          child.stdin.write("terminate\n");
          const [result] = await Promise.all([removed, ended]);
          assert.deepEqual(result, { webhook_terminated: id });

          // Wait inside the subscription scope so cleanup cannot stop a retained refresh timer.
          await delay(Math.max(0, refreshDeadline - Date.now()));
          assert.deepEqual(exchanges.map(({ method }) => method), ["events/subscribe"]);
        }, () => subscription.cancel());

        assert.deepEqual(exchanges.map(({ method }) => method), ["events/subscribe"]);
        await assert.rejects(within(events.subscribe(options), 4_000),
          (error) => error.kind === "forbidden");
        assert.deepEqual(exchanges.map(({ method }) => method), ["events/subscribe", "events/subscribe"]);
        return { transport: "http", terminated: "forbidden", freshSubscribe: "forbidden" };
      }, () => client.close());
    }));
}

const args = process.argv.slice(2);
const modes = [
  "stdio", "http", "plug", "concurrent-push", "silent-push", "silent-push-cursorless", "webhook",
  "webhook-routes", "webhook-removal", "webhook-retirement", "webhook-retirement-retry",
  "webhook-termination", "webhook-cursorless",
];
assert.ok(args.length === 0 || (args.length === 1 && modes.some((mode) => args[0] === `--${mode}`)),
  `usage: npm run check:events -- [${modes.map((mode) => `--${mode}`).join("|")}]`);
const selected = args.length === 0 ? modes : [args[0].slice(2)];
const results = { events: [] };
for (const mode of selected) {
  if (mode === "silent-push") results.silentPush = await silentPush({
    name: "counter.changed", arguments: { region: "Silent region" },
    startCursor: "before", heartbeatCursor: "after-heartbeat",
  });
  else if (mode === "silent-push-cursorless") results.silentCursorlessPush = await silentPush({
    name: cursorlessType, arguments: { region: idleCursorlessRegion },
    startCursor: null, heartbeatCursor: null,
  });
  else if (mode === "concurrent-push") {
    results.concurrentPush = [await concurrentPush("http"), await concurrentPush("plug")];
  } else if (mode === "webhook") results.webhookMessages = await webhook();
  else if (mode === "webhook-routes") results.webhookRoutes = await webhookRoutes();
  else if (mode === "webhook-removal") results.webhookRemoval = await webhookRemoval();
  else if (mode === "webhook-retirement") results.webhookRetirement = await webhookRemoval("retirement");
  else if (mode === "webhook-retirement-retry") results.webhookRetirementRetry = await webhookRemoval("retry");
  else if (mode === "webhook-termination") results.webhookTermination = await webhookTermination();
  else if (mode === "webhook-cursorless") results.webhookCursorless = await webhookRoutes(true);
  else results.events.push(await (mode === "stdio" ? stdio() : http(mode)));
}
process.stdout.write(JSON.stringify(results) + "\n");
