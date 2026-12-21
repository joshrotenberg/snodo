# Embedded OAuth authorization server, 2026-12-21

Issue #481 adds an authorization server for MCP applications that already
authenticate their own users. The prior `snodo_oauth` README put authorization
server implementation outside the package's scope.
[Issue #481](https://github.com/joshrotenberg/snodo/issues/481).

## Decision

Ship the authorization server in `snodo_oauth` alongside the OAuth client and
resource server support. The authorization server serves the OAuth endpoints
and issues opaque access tokens. The application owns user accounts, sessions,
and the consent flow. The package's store-backed verifier lets the resource
server use the same authorization state to validate those tokens.

Applications that use a separate issuer keep the existing resource server
integration. An application that embeds the issuer can start with the memory
store or implement the same store behaviour for durable or shared state. The
shared ExUnit suite exercises the store callbacks, including atomic request
and grant consumption and revocation.
[Authorization server setup](../../integrations/oauth/README.md#authorization-server).
