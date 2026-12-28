# AGENTS.md: interop

Three independent checks against pinned third-party code. Each directory has a README with details. The root [AGENTS.md](../AGENTS.md) applies here too.

## official_client

The official TypeScript client against Snodo servers, and `Snodo.Client`
against the official TypeScript Events server over stdio and HTTP. SDK
versions are pinned in `official_client/package.json`. These are part of the
gates in the root `AGENTS.md`.

```sh
MIX_ENV=dev mix compile
(cd integrations/oauth && MIX_ENV=dev mix compile)
(cd extensions/events && MIX_ENV=dev mix compile)
(cd integrations/plug && MIX_ENV=dev mix compile)
cd interop/official_client
npm ci --ignore-scripts
npm run check             # baseline, MRTR, progress, OAuth, and Events in both directions
```

The `*_fixture.exs` files are Snodo servers under test. `events_client.exs`
exercises the official TypeScript server. A change to wire shapes, transports, MRTR, progress, OAuth, or Events should keep the acceptance checks passing. `oauth_fixture.exs` loads the code compiled in `integrations/oauth` (`MIX_BUILD_PATH` or `SNODO_OAUTH_BUILD` override the build directory). `check_hexpm.mjs` exercises a separate consumer and is not part of `npm run check`.

## official_python

The unmodified official Python `mcp` client (version pinned in `official_python/pyproject.toml`, dependencies locked in `uv.lock`) checks stdio and HTTP across 2026-07-28, 2025-11-25, and 2025-06-18. Modern MRTR elicitation and progress run on both transports, and so do initialize-era sessions, whose server-initiated elicitation and sampling the client's callbacks answer. The Events check uses
the same fixture as TypeScript for discovery and polling on both transports.

```sh
MIX_ENV=dev mix compile
(cd extensions/events && MIX_ENV=dev mix compile)
cd interop/official_python
uv sync --frozen
uv run --frozen python check.py
```

The local fixture serves the baseline operations. The MRTR and progress checks reuse the same public server fixtures as the TypeScript client.

## schema_validation

Validates messages the real server emits against the official JSON Schema for 2026-07-28 with AJV (draft 2020-12), plus negative controls that must fail. Run it when a change affects anything on the wire.

```sh
ERL_FLAGS='+S 4:4' mix compile --warnings-as-errors
(cd extensions/events && mix compile --warnings-as-errors)
cd interop/schema_validation
npm ci --ignore-scripts --no-audit --no-fund
npm run check
```

`schema.json` and `provenance.json` record the pinned schema and where it came from. The operations in the corpus are driven from `check.mjs` against the server in `fixture.exs`. When the server gains a new message shape, add an operation that emits it, so it is validated along with its negative control.

## Rules

- Install with `npm ci --ignore-scripts`. Do not run `npm install`, and do not add packages without a reviewed lockfile change.
- Do not modify the pinned client or schema to make a check pass. A failing check means snodo's output, or the check, needs a reviewed change.
