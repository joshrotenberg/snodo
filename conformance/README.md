# Conformance workspace

The internal wire contract runs with `mix snodo.contract`. Its implementation,
unsupported, unmeasured, and official evidence buckets stay separate.

The official runner has two legs. The server leg runs its scenarios against
the combined fixture. The [client leg](#client-leg) runs `Snodo.Client` against
the runner's own scenario servers. `run.mjs` runs them as lanes, each with its
own score and baseline, and runs the [skills scenarios](#skills-scenarios) in
the `server`, `server-plug`, and `client` lanes: `server`, `client`, `client-2025-11-25`, and the
[additional server lanes](#additional-server-lanes) `server-plug`,
`server-proxy`, `server-2025-11-25`, `server-plug-2025-11-25`,
`server-2025-11-25-sessionless`, and `server-2025-06-18`.

## Latest external measurement

The frozen alpha.12 runner passes **37/37 exercised whole required scenarios**
on 2026-10-22, the same score the alpha.11 runner gave on 2026-09-29, up from
32/37 on 2026-09-26 and 22/37 on August 25. All 37 required scenarios and 13
unscored extension/pending scenarios were attempted. This is the frozen
runner's own score for its 37 scenarios. It is not full protocol conformance:
the runner does not cover every requirement of the revision, and a green lane
means "matches the reviewed baseline".

Required checks: **120 success, 0 failure, 0 skipped, 0 warning, 1 info**.
alpha.12 adds `tools-list-deterministic-order`, which passes, and accepts the
flat Tasks result in its `wire-schema-valid` checks, which alpha.11 rejected.
Its 2025-11-25 and 2026-07-28 requirement manifests are byte-identical to
alpha.11's.

Since 2026-09-26, the fixture serves the deprecated (SEP-2577) sampling and
roots input requests through `Snodo.Sampling` and `Snodo.Roots`: the tools
`test_input_required_result_sampling`, `test_input_required_result_list_roots`,
`test_input_required_result_multiple_inputs`,
`test_input_required_result_capabilities`, and the `server-stateless`
diagnostic `test_missing_capability`, which the dialect refuses with `-32021`
when the client has not declared `sampling`. Six checks that failed now pass,
and the runner reaches three `-complete` checks it could not emit before.

- [Current human-readable report](results/2026-10-22-alpha.12-summary.md)
- [Current machine-readable report](results/2026-10-22-alpha.12-summary.json)
- [Retained per-check outcomes](results/2026-10-22-alpha.12-checks.json)
- [Historical September 29 alpha.11 report](results/2026-09-29-alpha.11-summary.md)
- [Historical September 26 report](results/2026-09-26-alpha.11-summary.md)
- [Historical September 14 report](results/2026-09-14-alpha.11-summary.md)
- [Historical August 25 report](results/2026-07-28-alpha.11-summary.md)

## Reproducible regression lane

From the repository root:

```sh
mix deps.get
mix compile --warnings-as-errors
cd conformance/fixture
mix deps.get
mix compile --warnings-as-errors
cd ..
npm ci --ignore-scripts
npm test
npm run check
npm run check:client
npm run check:client:2025-11-25
npm run check:plug
npm run check:proxy
npm run check:2025-11-25
npm run check:plug:2025-11-25
npm run check:2025-11-25-sessionless
npm run check:2025-06-18
```

`conformance/fixture` is a small Mix project, never published, that puts the
core, `snodo_tasks`, `snodo_plug`, and Bandit on one code path for
`fixture_server.exs`.

The launcher uses the dev build and starts the combined fixture on an
OS-assigned loopback port. Startup, runner execution, and shutdown are bounded;
stdin EOF shuts down the fixture. No public application services are contacted.
Each invocation creates a fresh directory under `tmp/conformance/server/` or
`tmp/conformance/client/` (override with `MCP_CONFORMANCE_OUTPUT`), keeping
stale files out of the score.

The frozen manifest is vendored at
[requirements/2026-07-28.yaml](requirements/2026-07-28.yaml), from commit
`c321dd32035556e6769d3724a8ee97d87c3faaac`. Both the internal contract and managed
runner verify SHA-256
`ae2f4f6210fd729e2e318edd5bbfa31a43cee0bc608e48052fa26dbf1d939b57`.
The managed runner additionally verifies the installed manifest is byte-identical.
The npm lockfile pins alpha.12 and its transitive dependencies; use `npm ci`,
not a moving `npx` dependency resolution, for comparable runs.

[Protocol CI](../.github/workflows/protocol.yml) runs this lane and uploads raw
checks, runner/fixture logs, and the summary even when the regression check fails.
Each run also appends its Markdown summary to the job's step summary.
It runs on every pull request and every push to `main`.

## Canary and dependency updates

The [conformance canary](../.github/workflows/canary.yml) runs weekly and on
demand. It runs all seven lanes (native, Plug, proxy, both initialize-era
servers, and both clients) against the runner's `alpha` dist-tag and a build
of upstream `main`, with `MCP_CONFORMANCE_RUNNER` pointing `run.mjs` at
that build. In that mode the pinned version and installed-manifest checks are
skipped. The runner's own frozen manifest is used, so scenarios added after the
pin appear as baseline differences. Differences or execution errors fail the
lane and open or comment on one issue per affected lane, labeled `area/ci`,
grouping both runner sources. A raw runner exit of 1 alone does not trigger an
issue when the reviewed baseline matches. Each report includes the resolved
runner version or commit, the pin, a bounded excerpt of exact differences,
and a run link. Missing summaries or artifacts are reported as execution
errors. Artifacts retain full summaries, logs, and raw checks for 30 days.
The report job alone has issue-write permission. This workflow is not a
required check, and it never updates the pin or baselines.

[Dependabot](../.github/dependabot.yml) proposes weekly updates for the npm
lockfiles in `conformance/`, `interop/official_client/`, and
`interop/schema_validation/`, and for the GitHub Actions in use. A runner or
official client bump fails its pinned lane until the pin, the baseline, and the
check inventory are updated in a reviewed change.

## Honest baseline policy

[expected-failures.json](expected-failures.json) is a reviewed,
`scenario:check-id` regression baseline, not a conformance waiver. It covers
required and unscored failures separately by their exact keys. Where the runner
repeats a check ID for parameterized cases, the report preserves each occurrence
with a numbered suffix.

Its human-readable `checkInventory` also pins every check ID and its ordered
status occurrences across all 53 required and unscored scenarios, including the
three [skills scenarios](#skills-scenarios). Repeated IDs
retain every occurrence rather than collapsing to one status. This inventory is
checked in from reviewed raw evidence; the runner never updates it automatically.

The gate fails on new failures, stale expected failures, missing/extra scenario
artifacts, empty or malformed checks, new/stale excluded required scenarios,
and every missing, new, or changed check/status occurrence. This includes a
success becoming skipped or warning inside an already-failing or unscored
scenario. Even newly passing checks require a deliberate baseline review.
A failure-free scenario counts only when it has semantic successes and no
warnings or skipped checks; a schema-only success cannot stand in for a fixture.

The official runner exits **0** since 2026-09-29: its exit code follows the
scored scenarios. Under alpha.11 the eight unscored Tasks wire-schema failures
stayed in the baseline as failures; alpha.12 passes them, and the server
baseline has no expected failures. The managed lane exits **0** only when every
check matches the reviewed baseline; the report retains the runner exit code,
failures, and the **37/37** score. Never call a passing regression gate full protocol
conformance.

## Manual runner

To investigate a single case:

```sh
cd conformance/fixture
MCP_PORT=3001 mix run ../fixture_server.exs
```

Set `MCP_FIXTURE_TRANSPORT=plug` to serve it through `Snodo.Transport.Plug` on
Bandit, and `MCP_FIXTURE_PROFILE=legacy` for the initialize-era runtime.

In another terminal, from `conformance`:

```sh
node node_modules/@modelcontextprotocol/conformance/dist/index.js server \
  --url http://127.0.0.1:3001/mcp \
  --scenario input-required-result-basic-elicitation \
  --spec-version 2026-07-28 --force
```

The managed lane runs `--requirements 2026-07-28`, never a moving `--suite all`.

## Draft Events server scenarios

On 2026-12-30, the draft Events server runner from
[conformance#521 at `916ea9c`](https://github.com/modelcontextprotocol/conformance/tree/916ea9cc89f4bd384b16afae7767ea4ef612bba8)
ran `events-discovery`, `events-poll`, and `events-push` on Node.js 26.15.1
against the Events SDK fixture at Snodo revision `728e3cc`. The native and
Plug listeners produced the same check outcomes on MCP 2026-07-28.

- The runner sent `region` in the opening poll and push bodies without
  `Mcp-Param-Region`. Both listeners returned HTTP 400 with `-32020` before
  delivering events. A direct probe added the mirror and got a poll
  result and a push stream with an active notification on each listener.
  The mirror is required for this fixture's annotated argument.
  [Events argument mirrors](https://github.com/modelcontextprotocol/ext-events/blob/537c03d0815f422ce2b347651185164d53abbd32/specification/beta/events/events.mdx#custom-headers-from-subscription-arguments)
- The discovery scenario requested `eventsListChanged` without declaring
  the Events client capability. Both listeners returned an empty
  acknowledged filter. With the capability declared and the same filter,
  each listener acknowledged the filter and delivered a catalog change
  notification on that stream.

| Fixture and scenario, per listener | Success | Failure | Warning | Skipped |
| --- | ---: | ---: | ---: | ---: |
| Stock discovery | 13 | 1 | 1 | 3 |
| Stock poll | 1 | 40 | 0 | 0 |
| Stock push | 6 | 24 | 2 | 0 |
| Scratch poll with the mirror annotation removed | 28 | 7 | 6 | 0 |
| Scratch push with the mirror annotation removed | 20 | 5 | 7 | 0 |

The draft runner can mark an untestable check as a failure or warning.
Removing the annotation in a scratch fixture let the runner reach the
delivery checks. It also left the two argument-mirror checks untestable,
which accounts for two warnings per scratch run. The other failures and
warnings named prerequisites, including the draft runner's catalog and
quota controls.

Use the [Events SDK fixture setup](../interop/AGENTS.md#official_client) to
compile the fixture, then start it from the repository root. Use
`--concurrent-push-plug` for the Plug listener.

```sh
elixir interop/official_client/events_fixture.exs --concurrent-push-http
```

From a separate checkout of the draft runner at the commit above, install
with `npm ci --ignore-scripts` and use the fixture's printed URL. Run each
of `events-discovery`, `events-poll`, and `events-push` in its own invocation
on each listener. Start a fresh fixture before every invocation and before
each direct probe or scratch comparison.

```sh
npm start -- server --url "$MCP_URL" --scenario events-poll \
  --spec-version 2026-07-28 --force --timeout 60000
```

[Snodo #428](https://github.com/joshrotenberg/snodo/issues/428) tracks the
Events extension, and [conformance#541](https://github.com/modelcontextprotocol/conformance/pull/541)
tracks the draft client scenarios.

## Tasks and pending scenarios

Tasks is extension-only: its scenarios do not increase the 37-scenario core score.
The 2026-10-22 alpha.12 run retains all **35 Tasks-specific assertions
passing** and the upstream status-notification check skipped. All nine generic
wire-schema checks pass. Under alpha.11, eight of them failed because the runner
validated the extension-defined flat `CreateTaskResult` against the core
`CallToolResult`, which requires `content`.

The pending JSON Schema, standard HTTP-header, and custom-header server
validation probes pass 8/8, 14/14, and 10/10 checks. The custom-header scenario
calls the fixture's `custom_header_region` tool, whose `region` argument carries
`x-mcp-header`. These results do not establish general complete schema
validation.

## Skills scenarios

The pinned runner has seven SEP-2640 skills scenarios that its frozen
requirement sets do not list. `run.mjs` runs them in the lanes that name them
in `extensions`, each with `--scenario` after the requirement set, into the
same run directory, and reports them as unscored with reason `extension`. The
frozen manifests stay untouched. For the server lanes, `run.mjs` starts the
fixture with `MCP_FIXTURE_SKILLS=1`, which adds `SnodoTest.Conformance.Skills`
(one skill with a `references/` subdirectory) to the 2026-07-28 runtime.

- `server` and `server-plug` run `sep-2640-skills-directory`,
  `sep-2640-skills-enumeration`, and `sep-2640-skills-manifest`. On
  2026-11-12 `sep-2640-skills-manifest` passes all five of its checks: the
  SKILL.md resource is `text/markdown`, takes its name and description from
  the frontmatter, and its last path segment equals the name. The other two
  scenarios fail seven checks, recorded in `expected-failures.json`, because
  the runner does not declare `io.modelcontextprotocol/skills` in its client
  capabilities and `Snodo.Skills`, like every `Snodo.Extension`, answers
  `skills/list`, `skills/get`, and `resources/directory/read` only for
  clients that declare it. The runner gets -32021, and the 25 checks that need
  a listing are skipped. The four capability checks pass. The
  Plug lane matches the native lane check for check.
- `client` runs `sep-2640-client-no-prefetch`,
  `sep-2640-client-verify-digest`, `sep-2640-client-verify-size`, and
  `sep-2640-client-verify-frontmatter`. All four checks pass: the harness
  lists skills without reading a file, and `Snodo.Skills.Client.load/3`
  refuses the tampered SKILL.md for a digest, size, or frontmatter mismatch,
  so the supporting file is never read.

The scenario lists live in [extensions.mjs](extensions.mjs), which `run.mjs`
and the runner-script tests share. The 2026-11-12 per-check outcomes of both
lanes, skills scenarios included, are retained in
[results/2026-11-12-alpha.12-checks.json](results/2026-11-12-alpha.12-checks.json)
and
[results/2026-11-12-client-alpha.12-checks.json](results/2026-11-12-client-alpha.12-checks.json);
`npm test` scores them against the reviewed baselines, and checks that the
seven option-B failures are the only expected server failures and do not mask
a regression in another skills check.

## Additional server lanes

- `server-plug` runs the same 2026-07-28 fixture through `Snodo.Transport.Plug`
  on Bandit instead of the native listener. On 2026-10-22 it matched the native
  lane check for check (37/37), so it shares `expected-failures.json`: any
  difference between the two listeners fails one of the gates.
- `server-proxy` serves the same fixture as a direct backend of `Snodo.Proxy`
  (empty prefix, so tool and prompt names are unchanged) on the native
  listener. It passes **33/37** required scenarios. The four failures are by
  design: the proxy does not route `completion/complete`, and it exposes
  resources as `mcp-proxy://<id>/<original-uri>`, so the three resource read
  scenarios do not find their fixed URIs. The unscored Tasks scenarios fail
  because the proxy does not route the Tasks extension. The pending
  `http-custom-header-server-validation` scenario passes: the proxy gives the
  HTTP adapter the merged tool's input schema through the extension
  `tool_input_schema/2` callback, so `Mcp-Param-*` headers are checked as they
  are for the fixture served directly. Its own baseline is
  [expected-failures-proxy.json](expected-failures-proxy.json).
- `server-2025-11-25` enables the initialize-era dialects next to 2026-07-28 on
  a fixture with tools, resources, prompts, completion, the sampling and
  elicitation tools, and a subscribable resource, starts the native listener
  with `sessions: true`, and runs the frozen 2025-11-25 requirement set. That
  set is the upstream reconstruction from alpha.10 (see the header of
  [requirements/2025-11-25.yaml](requirements/2025-11-25.yaml)), pinned by
  SHA-256. It passes **30/30** required scenarios, with no expected failures
  in [expected-failures-2025-11-25.json](expected-failures-2025-11-25.json).
- `server-plug-2025-11-25` runs the same requirement set through
  `Snodo.Transport.Plug` on Bandit with a `Snodo.Session.Manager`, and shares
  the native lane's baseline, so any difference between the two listeners
  fails a gate.
- `server-2025-11-25-sessionless` runs the same fixture and set with sessions
  off, the default, and passes **23/30**. The failures are the scenarios that
  need a session: server-initiated sampling and elicitation,
  `resources/subscribe` and `resources/unsubscribe`, and the warning that no
  session ID is issued. They are listed with reasons in
  [expected-failures-2025-11-25-sessionless.json](expected-failures-2025-11-25-sessionless.json).
- `server-2025-06-18` runs `--spec-version 2025-06-18 --suite active` on the
  same fixture with sessions on. No frozen requirement set exists for
  2025-06-18, so all 27 scenarios are unscored; all 27 pass. The per-check
  baseline in
  [expected-failures-2025-06-18.json](expected-failures-2025-06-18.json) still
  gates every change.

Results: [Plug](results/2026-10-22-plug-alpha.12-summary.md),
[2025-11-25](results/2026-10-29-2025-11-25-alpha.12-summary.md),
[2025-11-25 sessionless](results/2026-10-29-2025-11-25-sessionless-alpha.12-summary.md),
[2025-06-18](results/2026-10-29-2025-06-18-alpha.12-summary.md). On 2026-10-29
the session lanes began passing the scenarios that need a session, and the
sessionless lane's per-check results were identical to the 2026-10-23
2025-11-25 run. Under alpha.12
the 2025-06-18 lane no longer runs `tools-list:tools-name-format`, the Plug lane
changes exactly as the native lane does, and the 2025-11-25 lane is unchanged.
On 2026-10-23 `logging-set-level` and `tools-call-with-logging` began passing in
both initialize-era lanes, with `logging/setLevel` and `notifications/message`
implemented.

## Client leg

`npm run check:client` runs `client --requirements 2026-07-28`: 32 required
scenarios and 7 unscored ones. For each scenario the runner starts a scenario
server and runs [client.exs](client.exs) with `mix run` from
`conformance/fixture`, whose build puts `snodo_oauth` on the code path, so the
fixture project must be compiled in the dev environment. The harness drives
`Snodo.Client` the way an application would and adds no protocol behavior:
discover, list tools, call the tools the scenario context names (or every
listed tool with arguments sampled from its schema), answer `input_required`
results through the client's input handlers (form, URL, sampling, and roots),
and list and read resources and prompts when the server advertises them. For
an `auth/*` scenario it installs a `Snodo.OAuth.Client` as the token provider,
stands in for the browser by following the authorization redirect to the
client's loopback listener, and takes pre-registered or client-credentials
settings from the scenario context. The runner scores the traffic its scenario
server records.

The 2026-10-22 alpha.12 run passes **31/32** whole required scenarios, as the
alpha.11 run did on 2026-09-30, up from 7/32 on 2026-09-29: every required `auth/*` scenario (metadata discovery at each
location, client ID metadata documents, dynamic client registration and
pre-registration, each token endpoint authentication method, scope selection
and step-up, the retry limit, resource indicators and the resource mismatch
check, `offline_access`, authorization server migration, and the `iss` checks)
and every non-auth scenario except `http-standard-headers`. Required checks:
429 success, 0 failure, 2 skipped, 0 warning. alpha.12 adds 24 passing checks:
`resource-parameter-*` checks in the `auth/metadata-*` and
`auth/token-endpoint-auth-*` scenarios, and a fourth
`sep-2243-x-mcp-header-primitive-only` occurrence in
`http-invalid-tool-headers`. The unscored
`auth/client-credentials-basic`, `auth/client-credentials-jwt`, and
`json-schema-2020-12-preservation` scenarios pass as well. The 2026-09-29 run,
before `Snodo.OAuth.Client` existed, passed 7/32; `request-metadata` passes
since that run because the harness installs input handlers for all four
kinds, so the client declares the deprecated `sampling` and `roots`
capabilities. The first run on 2026-09-26, before `Snodo.Client` sent
`Mcp-Param-*` headers, passed 4/32.

- [Client report](results/2026-10-22-client-alpha.12-summary.md)
- [Client machine-readable report](results/2026-10-22-client-alpha.12-summary.json)
- [Client per-check outcomes](results/2026-10-22-client-alpha.12-checks.json)
- [Historical September 30 alpha.11 client report](results/2026-09-30-client-alpha.11-summary.md)
- [Historical September 29 client report](results/2026-09-29-client-alpha.11-summary.md)
- [Historical September 26 client report](results/2026-09-26-client-alpha.11-summary.md)

[expected-failures-client.json](expected-failures-client.json) follows the
same policy as the server baseline, with every check of all 43 scenarios
pinned, including the four [skills scenarios](#skills-scenarios). The
remaining gaps:

- The unscored `auth/dpop`, `auth/dpop-nonce`,
  `auth/enterprise-managed-authorization`, and `auth/wif-jwt-bearer`
  scenarios: `Snodo.OAuth.Client` sends bearer tokens only and runs the
  authorization code or client credentials grant; DPoP (RFC 9449),
  enterprise-managed authorization (SEP-990), and workload identity
  federation are not implemented.
- `http-standard-headers` is excluded from the score: its `initialize` and
  `notifications/initialized` checks are skipped because a 2026-07-28 client
  sends neither method. Every method the client does send carries the correct
  `Mcp-Method` and `Mcp-Name` headers.

### 2025-11-25 client lane

`npm run check:client:2025-11-25` runs `client --requirements 2025-11-25`: the
18 required client scenarios of the frozen 2025-11-25 set and 7 unscored ones.
`run.mjs` passes the lane's revision to the harness in `SNODO_CLIENT_PROTOCOL`,
which pins `Snodo.Client` to it, so the client opens every scenario with
`initialize` and `notifications/initialized` and carries the session headers
afterwards. The 2026-07-28 lane pins 2026-07-28 the same way and sends no
probe, so its traffic is unchanged.

The 2026-10-22 alpha.12 run passes **16/18** required scenarios, as the
alpha.11 run did on 2026-09-30: `initialize`, `tools_call`, and all 14 required
`auth/*` scenarios, with `Snodo.OAuth.Client` as the token provider on the
`initialize` request and every request after it. Required checks: 232 success,
7 failure, 0 skipped, 0 warning, 312 info. alpha.12 adds 23 passing
`resource-parameter-*` checks and records six more `INFO` traffic entries in
`sse-retry`. The
unscored `auth/client-credentials-basic`, `auth/client-credentials-jwt`, and
`json-schema-2020-12-preservation` scenarios pass as well. The 2026-09-29 run,
before `Snodo.OAuth.Client` existed, passed 2/18.
[expected-failures-client-2025-11-25.json](expected-failures-client-2025-11-25.json)
pins every check of all 25 scenarios. The gaps:

- The unscored `auth/dpop`, `auth/dpop-nonce`,
  `auth/enterprise-managed-authorization`, and `auth/wif-jwt-bearer`
  scenarios, for the reasons the 2026-07-28 lane gives.
- `elicitation-sep1034-client-defaults`: the scenario server sends
  `elicitation/create` without a related request ID, which the TypeScript SDK
  server delivers only on the standalone `GET` event stream. `Snodo.Client`
  does not open that stream, so the server discards the request and the tool
  call times out. An elicitation that arrives on the event stream of the
  request in flight, or over stdio, is answered; the repository's own tests
  cover both.
- `sse-retry`: the scenario server negotiates 2025-03-26, a version the client
  does not speak, so the client closes the connection. The scenario also needs
  reconnection on the standalone `GET` stream.

- [2025-11-25 client report](results/2026-10-22-client-2025-11-25-alpha.12-summary.md)
- [2025-11-25 client machine-readable report](results/2026-10-22-client-2025-11-25-alpha.12-summary.json)
- [Historical September 30 alpha.11 2025-11-25 client report](results/2026-09-30-client-2025-11-25-alpha.11-summary.md)
- [Historical September 29 2025-11-25 client report](results/2026-09-29-client-2025-11-25-alpha.11-summary.md)

See [protocol-compliance.md](../guides/protocol-compliance.md) for architecture and
[MRTR documentation](../guides/interactive-operations.md) for semantics and remaining limits.
