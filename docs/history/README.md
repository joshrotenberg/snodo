# Project decision records

This directory holds dated decision records that explain the choices behind
the code, the alternatives considered, and the consequences. Write one
`YYYY-MM-DD-topic.md` file per decision. Decision records stay as written
after merge. Add a new dated record when a decision is superseded.

The [guides](../../guides) describe the current library.

- [GenServer tool experiment](2026-10-02-genserver-tools.md) explains why
  generated tools require explicit operation declarations and expose each
  operation by name.
- [JSON-RPC error HTTP status](2026-11-19-jsonrpc-error-http-status.md)
  explains why execution-phase -32602 and -32603 errors return HTTP 200 on
  the 2026-07-28 binding.
- [Events extension](2026-11-19-events-extension.md) records the decision to
  defer SEP-3415 and sketches an Events sibling package.
- [Executor load run](2026-11-20-executor-load.md) reports `mix snodo.load`
  results for 1,000 concurrent requests over stdio and HTTP, and which
  executor features they call for.
- [Embedded OAuth authorization server](2026-12-21-embedded-oauth-authorization-server.md)
  records the move to offering an embedded issuer and how applications own
  login, consent, and storage.
- [Events discovery and polling](2026-12-26-events-discovery-and-polling.md)
  revisits SEP-3415 after the TypeScript SDK implementation shipped.
- [Events push client scope](2026-12-27-events-push-client.md) records the
  reverse SDK probe and defines the first client-side push increment.
- [Initialize-era Tasks compatibility](2026-12-27-initialize-era-tasks.md)
  records the pinned SDK probes and scopes the first 2025-11-25 adapter.
