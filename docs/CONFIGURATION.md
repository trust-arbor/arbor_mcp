# ArborMCP Configuration Guide

This guide covers MCP configuration in the v2 source candidate. The Runtime
redesign is implemented; stable qualification remains open. Versioned installation
examples apply after the matching candidate is published.
See the [runtime guide](RUNTIME_GUIDE.md) for supervision, scheduling and limits.

## Dependency

Install the published RC through Hex:

```elixir
def deps do
  [
    {:arbor_mcp, "== 2.0.0-rc.10"}
  ]
end
```

On macOS/Darwin and Linux, the transitive `arbor_rpc` source package builds its
helper when a C17 compiler is available. Without one, installation warns and
continues; HTTP-only and BEAM-only use remain available, while native subprocess
operations return `:native_helper_unavailable`. `ARBOR_RPC_NATIVE=required`
requires the build; `skip` omits it. `CC` selects one compiler executable.
Releases using native subprocesses must include the built helper and do not
invoke a runtime compiler. Windows
native subprocess operations are unsupported, while framing is separate. See
the [source-install policy](RELEASING.md).

For a standalone Cowboy HTTP server, add `{:plug_cowboy, "~> 2.7"}` and
`{:ranch, "== 1.8.1"}` to the host dependencies. For an owned Bandit listener, pin
`{:bandit, "== 1.14.1"}` and `{:thousand_island, "== 1.6.0"}`. Select Bandit
with `http_adapter: :bandit`; Cowboy remains the default. HTTP clients and
mounting `Arbor.MCP.HttpPlug` in an existing host need no additional listener.
See the [HTTP listener guide](HTTP_LISTENERS.md).

`ARBOR_RPC_PATH=/absolute/path/to/arbor_rpc` optionally selects local source
for shared-mechanics development; normal consumers resolve RPC from Hex. The released 1.x package remains `ex_mcp`; its earlier
`1.0.0-rc.5` release is the legacy-only characterization baseline.
To preserve its connection policy after upgrading, set:

```elixir
config :arbor_mcp, protocol_mode: :legacy_only
```

## Protocol Eras and Modes

The MCP implementation supports two wire-incompatible eras:

- **Legacy:** `2024-11-05`, `2025-03-26`, `2025-06-18`, and `2025-11-25`
  (the newest legacy revision).
- **Modern (latest stable):** `2026-07-28`, with stateless discovery and
  per-request context.

`protocol_mode` is the compatibility policy. Set it in application
configuration for a deployment default:

```elixir
config :arbor_mcp,
  protocol_mode: :prefer_modern,
  protocol_version: "2025-11-25"
```

The client defaults to `:prefer_modern`.
Production deployments should still set the mode explicitly when rollout
policy must not change with a dependency upgrade.

| Mode | Enabled versions, in preference order | Client establishment | Server acceptance |
|---|---|---|---|
| `:legacy_only` | 2025-11-25 → older legacy | `initialize` only | Legacy only |
| `:prefer_legacy` | Legacy revisions → 2026-07-28 | `initialize`, then a modern probe only after an eligible protocol failure on a live transport | Both eras |
| `:prefer_modern` | 2026-07-28 → legacy revisions | `server/discover`, then legacy fallback only with positive compatibility evidence on a live transport | Both eras |
| `:modern_only` | 2026-07-28 | `server/discover` only | Modern only |

The two preference modes differ when used by a client. On a server both accept
either era; their ordering controls the versions advertised by
`server/discover`. A stdio or BEAM connection pins its first valid modern
request or legacy `initialize` and rejects mixed-era traffic afterward.

Configure one client or server independently when canarying:

```elixir
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :http,
    url: "https://mcp.example.com/mcp",
    protocol_mode: :prefer_modern,
    era_probe_timeout: 2_000,
    era_cache_legacy_ttl: 300_000
  )

{:ok, server} =
  MyServer.start_link(
    transport: :stdio,
    protocol_mode: :prefer_legacy
  )

# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   protocol_mode: :prefer_legacy}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
forward "/mcp", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  protocol_mode: :prefer_legacy
```

Client mode options:

- `:era_probe_timeout` bounds the side-effect-free `server/discover` probe
  exchange, including a synchronous HTTP POST; the default is `2_000`
  milliseconds. Over stdio the probe is the first message a newly started
  server reads, so the wait also covers the server starting up (a BEAM under
  `mix run`, or `npx` or `uvx` on a cold cache, can take seconds); there the
  default is `:handshake_timeout`, as for a legacy `initialize`.
- `:handshake_timeout` bounds the legacy `initialize` exchange the same way;
  the default is `10_000` milliseconds.
- `:establish_timeout` bounds establishing the connection as a whole, probe,
  fallback, respawn, handshake and connection retries included; the default
  is `:handshake_timeout` plus the probe's bound (`:era_probe_timeout` or its
  default): 12 s, or 20 s over stdio. On expiry `start_link/1` fails with
  `{:error, :establish_timeout}`.
- `:era_cache_legacy_ttl` controls how long a legacy observation is reused;
  the default is `300_000` milliseconds. Modern observations do not expire
  and cannot be replaced by automatic fallback.
- `:reset_era_cache` clears the observation for the exact transport identity
  before connecting. Use it after an intentional endpoint upgrade, not as an
  automatic retry strategy.
- `:era_cache_key` supplies a stable identity for a custom transport that
  cannot be identified from its connected state. Never include raw secrets;
  ArborMCP hashes the configured identity.

Fallback is deliberately narrow. `:prefer_modern` sends `initialize` after
a probe in exactly these cases:

- **On the same connection**, when the probe's answer is evidence of a
  legacy server, as MCP 2026-07-28 defines it: a JSON-RPC error that is not
  a recognized modern one (over stdio, typically a live server's `-32601`),
  an UnsupportedProtocolVersionError (`-32022`) whose `supported` list names
  only legacy revisions, as a `protocol_mode: :legacy_only` server sends
  (`initialize` then offers the client's preferred listed revision), an HTTP
  `400`, `404` or `405` rejection of the probe, or an HTTP probe that gets
  no answer within `:era_probe_timeout`. Each HTTP POST stands alone,
  so a late answer to the probe cannot reach the `initialize` that follows.
- **On a fresh stdio process**, when the stdio server exits without
  answering the probe at all, as Python `mcp` 1.8 and earlier do, or the
  probe gets no answer within its bound. A late answer could still arrive
  on that pipe, so the client closes the process (EOF, then TERM and KILL)
  and, once that close is confirmed, starts a fresh one from the same
  options and initializes it. That happens once per connection attempt,
  within `:establish_timeout`. When the first process cannot be confirmed
  stopped, no second one is started, no `:retry_policy` or reconnect starts
  one either, and `start_link/1` returns
  `{:error, {:transport_connect_failed, {:probed_server_stop_unconfirmed, %{probe: ..., cleanup: ...}}}}`.
  A modern-only server fails on that `initialize` with the versions it
  supports.

Nothing else triggers `initialize`: any other recognized modern error, an
authentication error, a cached-modern probe failure, any other transport
failure, and over stdio malformed output all fail the connection.
Malformed output is a JSON-looking line (one starting with `{` or `[`) that
is not valid JSON-RPC, a JSON-RPC message other than a notification that is
not the answer to the probe (a response to another id, say), a frame cut
off when the server exits, or one larger than `:max_frame_bytes`. Two kinds
of output are no answer at all: valid JSON-RPC notifications, which the
probe skips while it waits (a log message, say), and non-JSON lines such as
banners and logs, which the stdio transport ignores everywhere. A server
that sends only those and then exits counts as exiting without answering. Similarly, `:prefer_legacy`
probes modern only after a protocol-level legacy failure while the transport
remains usable. Strict modes never fall back or respawn.

`protocol_version` is a legacy revision preference, not an era switch or a
statement of the latest upstream MCP revision. The
application-level value and the compatibility helper
`Arbor.MCP.protocol_version/0` retain their rc.5 legacy semantics during the soak;
use `protocol_mode` to enable modern negotiation. A per-client modern
`protocol_version` is honored only when its mode enables the modern era.

For legacy Streamable HTTP, `initialize` negotiates the version from
`params.protocolVersion`; it does not require an `MCP-Protocol-Version` HTTP
header. When `protocol_version_required: true`, every subsequent request must
carry exactly one header matching the version stored for that server-issued
session. ArborMCP always rejects an explicit malformed, unsupported, duplicate, or
session-mismatched header, even when missing-header enforcement is disabled.
Modern requests always carry matching HTTP and `_meta` protocol versions.

The server issues a legacy Streamable HTTP session only for `initialize` and
atomically allows one initialization attempt. It exposes the session ID only
after a successful response binds that exact negotiated version. Later POST
and GET/SSE requests require the issued initialized session; failed or
abandoned initialization is terminated. The deprecated 2024 HTTP+SSE endpoint
uses its separate endpoint-event handshake and is unaffected by this rule.

Use the public negotiator for legacy compatibility checks:

```elixir
Arbor.MCP.Protocol.VersionNegotiator.supported?("2025-11-25")
```

See the [migration rollout](guides/MIGRATING_V1_TO_V2.md#8-cut-over-with-a-cold-restart-and-retain-a-rollback-path)
and the [architecture era model](ARCHITECTURE.md#protocol-era-model) before
changing a production default.

## OAuth Client Registration

Modern authorization uses an explicit client registration strategy in the
HTTP transport's `:auth` map. Choose one `auth` value below and pass it as
`auth: auth` when starting the HTTP client:

```elixir
# Credentials established with this authorization server. Resolve secrets at
# use time rather than embedding them in application configuration.
auth = %{
  client_registration:
    {:pre_registered, "client-id", {:env, "MCP_CLIENT_SECRET"}},
  credential_issuer: "https://auth.example.com"
}

# Portable, self-hosted Client ID Metadata Document.
auth = %{
  client_registration:
    {:cimd, "https://client.example/oauth/metadata.json"},
  private_key: signing_jwk,
  signing_algorithm: "ES256",
  key_id: "client-key-1"
}

# Automatic compatibility fallback. DCR is used only when advertised.
auth = %{
  client_registration: :auto,
  client_metadata_url: "https://client.example/oauth/metadata.json",
  application_type: :native,
  redirect_port: 8080
}
```

Registration priority is pre-registered credentials, a configured CIMD URL
when the authorization server sets
`client_id_metadata_document_supported: true`, deprecated DCR when it exposes
`registration_endpoint`, then an actionable error. `:auto` never fabricates a
metadata URL. Existing `client_id` / `client_secret` keys remain accepted as
1.x compatibility aliases and, like the explicit pre-registered strategy,
require `credential_issuer`.

A CIMD client ID must be an exact HTTPS URL with a non-root path. The JSON
document at that URL must repeat the same `client_id` byte-for-byte and include
non-empty `client_name` and `redirect_uris`. Use
`Arbor.MCP.Authorization.ClientIdMetadata.build_metadata/1` and `validate/2` before
publishing it. For `private_key_jwt`, publish `jwks_uri` or inline `jwks` and
configure the matching private key locally; ArborMCP will not downgrade to a
weaker token authentication method if assertion construction fails.

DCR requires an explicit `application_type: :native | :web` and stable local
`redirect_port`. Registration rejections retain the authorization server's
error response so redirect-policy failures are actionable. ArborMCP does not
silently change the application type or redirect URI.

Automatic authorization-code flows require the discovered AS metadata to include
`"S256"` in `code_challenge_methods_supported`. Missing, malformed or unsupported
advertisements return `{:error, :pkce_s256_not_supported}` before authorization
or token exchange. Guessed fallback endpoints do not establish PKCE support.
Hosts using the lower-level `OAuthFlow` helpers directly must verify the AS's
PKCE support before starting their own flow.

### Enterprise IdP client authentication

`Arbor.MCP.Authorization.FullOAuthFlow.execute/1` and
`Arbor.MCP.Authorization.EnterpriseFlow.execute/1` accept optional `:idp_auth`
for the ID-token-to-ID-JAG exchange. Omitting it (or passing `nil`) retains the
existing public-client exchange. It configures the application's registration
at the IdP, independently of its registration at the resource authorization
server; it does not select or allowlist IdP vendors.

```elixir
idp_auth = %{
  issuer: "https://idp.example",
  client_id: "app-at-idp",
  auth_method: :client_secret_basic,
  client_secret: System.fetch_env!("IDP_CLIENT_SECRET")
}

Arbor.MCP.Authorization.FullOAuthFlow.execute(%{
  resource_url: "https://mcp.example/mcp",
  idp_id_token: id_token,
  idp_auth: idp_auth,
  client_id: "app-at-resource-as",
  client_secret: System.fetch_env!("RESOURCE_AS_CLIENT_SECRET"),
  credential_issuer: "https://resource-as.example"
})
```

| `idp_auth` field | Meaning |
| --- | --- |
| `:issuer` | Required exact IdP issuer identifier; discovery must match it. |
| `:client_id` | Required client ID registered at that IdP. |
| `:auth_method` | Required `:client_secret_basic`, `:client_secret_post`, or `:private_key_jwt`. |
| `:client_secret` | Required nonempty secret for Basic or POST authentication. |
| `:private_key` | Required signing key for JWT authentication, as a JOSE JWK, JWK map, or PEM string. |
| `:signing_algorithm` | JWT asymmetric signing algorithm; defaults to `"RS256"`. It must agree with advertised signing metadata when present. |
| `:key_id` | Optional JWT header key identifier. |

For JWT authentication, use `:private_key` and optionally `:signing_algorithm`
and `:key_id` instead of `:client_secret`. The assertion's issuer and subject
are the IdP client ID; its audience is the discovered IdP token endpoint,
following [OIDC client authentication](https://openid.net/specs/openid-connect-core-1_0.html#ClientAuthentication).
The token exchange's separate `audience` parameter remains the resource AS issuer.

The configured method must be advertised; absent method metadata defaults to
Basic. Malformed config, issuer/endpoint mismatches, unsupported methods,
incompatible signing metadata and signing failures return errors before the
IdP token POST. There is no retry using another method or the AS credentials.
Existing `:idp_issuer`, `:idp_client_id`, and `:idp_token_endpoint`, if supplied,
must agree; otherwise `:idp_token_endpoint` is discovered and can be omitted.

The existing metadata policy below applies to IdP discovery as well. Hardened
IdP token requests use `:oauth_http` options and reject redirects. The caller
remains responsible for acquiring the ID token using the same IdP registration.

### Enterprise resource-AS authentication and subject tokens

Both orchestrators accept optional `:as_auth` with the same map fields and
methods as `:idp_auth`. It describes a separate registration at the resource
authorization server. Its issuer, client ID and any configured AS endpoint must
match discovery and existing identifiers. The chosen method and signing
algorithm must agree with AS metadata. A JWT client assertion targets the AS
issuer; it is distinct from the ID-JAG carried in the grant's `assertion` field.
Neither leg borrows credentials from the other. Existing AS behavior is retained
when `:as_auth` is absent. Conflicting registration strategies fail; a configured
CIMD strategy can use JWT authentication with the same metadata-document ID.

```elixir
Arbor.MCP.Authorization.EnterpriseFlow.execute(%{
  as_issuer: "https://resource-as.example",
  resource_url: "https://mcp.example/mcp",
  idp_subject: %{type: :refresh_token, token: idp_refresh_token},
  idp_auth: idp_auth,
  as_auth: %{
    issuer: "https://resource-as.example",
    client_id: "app-at-resource-as",
    auth_method: :private_key_jwt,
    private_key: resource_as_key,
    signing_algorithm: "ES256"
  }
})
```

`:idp_subject` selects `:id_token`, `:refresh_token` or `:saml2` with a nonempty
`:token`. Existing `:id_token` (`EnterpriseFlow`) and `:idp_id_token`
(`FullOAuthFlow`) remain accepted; conflicting subject inputs fail. SAML input
requires `:idp_auth`: the orchestrator requests a refresh token using
`openid offline_access`, then exchanges that refresh token for an ID-JAG.
The host supplies the SAML assertion in its RFC 8693 representation; the IdP
validates its signature, audience-to-client mapping and enterprise policy.
The library does not provide an initial SAML login or XML validation service.

`FullOAuthFlow` recognizes `authorization_grant_profiles_supported` with
`urn:ietf:params:oauth:grant-profile:id-jag`. An explicit profile list that
excludes ID-JAG is rejected before registration or token exchange. For existing
host-configured enterprise flows, older metadata without the field retains the
JWT-bearer compatibility path. `EnterpriseFlow` is explicitly host-selected.
AS metadata publication can include the profile field, but advertising it does
not implement the host's token endpoint or issuance policy.

### ID-JAG resource policy

`IdJag.create/1`, `IdJag.validate/2` and `IdJagHandler.handle_grant/1` default to
requiring `resource`. Explicit `resource_policy: :if_present` permits omission,
as the enterprise profile allows. Validation still requires a trusted
`:expected_resource`; any present claim must equal it, and `null` is rejected.
Audience, signature and other claim checks remain in force.

The host authorization server must restrict issued access tokens to the
authorized MCP resource, including when it accepts an ID-JAG without the claim.
These helpers do not supply replay storage, tenant policy or a complete OAuth
authorization server. See the [requirement evidence](MCP_REQUIREMENTS.md) for
qualified profiles and remaining obligations.
`EnterpriseFlow` takes `:id_token` instead of `:idp_id_token`, an `:as_issuer`,
and its AS endpoint/scope/resource options. Without `:as_auth`, it retains its
public-client AS grant; `FullOAuthFlow` retains its existing public or
Basic-authenticated cross-app AS grant.

### OAuth metadata network policy

CIMD, Protected Resource Metadata, OIDC/RFC 8414 authorization-server
metadata, and JWKS retrieval use one fail-closed outbound fetch boundary.
Metadata URLs must use HTTPS, including in local development. Each hostname is
resolved on every redirect hop; a DNS answer containing any private, loopback,
link-local, reserved, documentation, or otherwise non-public IPv4/IPv6 address
is rejected. The connection is pinned to an approved address while the original
hostname remains the TLS SNI and certificate-validation name.

Defaults can be tightened globally:

```elixir
config :arbor_mcp, :oauth_metadata_fetch,
  max_redirects: 3,
  max_response_bytes: 262_144,
  max_aggregate_bytes: 524_288,
  dns_timeout_ms: 1_000,
  connect_timeout_ms: 2_000,
  request_timeout_ms: 5_000,
  allowed_redirect_origins: [],
  # DER-encoded CAs to trust instead of the OS store (default nil). This is
  # separate from :oauth_http, which covers token and registration requests.
  cacerts: nil
```

Redirects remain on the current origin by default. If a provider deliberately
hosts metadata on another origin, list each destination as an exact HTTPS
origin such as `https://metadata.example.com`; wildcards and URL paths are not
accepted. Every allowed destination still receives fresh DNS/IP validation.

The metadata client sends only `Accept`, `Accept-Encoding: identity`, and a
non-secret user agent. It never inherits MCP transport headers, authorization,
cookies, client secrets, or proxy credentials. Compressed responses are
rejected and the default client enforces the byte limit while streaming.

The legacy custom metadata-client shapes `get(url)` and `get(url, headers)` are
no longer accepted because they can re-resolve DNS after validation. A custom
`:http_client` must implement:

```elixir
get(uri, approved_address, options)
```

It must connect directly to `approved_address`, preserve `uri.host` for TLS and
HTTP host validation, use only `options[:request_headers]`, enforce
`options[:connect_timeout_ms]`, `options[:request_timeout_ms]`, and
`options[:max_response_bytes]` while streaming, verify TLS peers against
`options[:cacerts]` when it is set, and return
`{:ok, %{status: integer, headers: list, body: binary}}`. Per-flow overrides go
under `metadata_fetch: [...]`; use them only for a tighter policy or an exact
provider redirect.

### Issuer-bound credential persistence

Pre-registered credentials require `credential_issuer` on every protocol
version, including the default legacy revision (`2025-11-25`), the
`client_id` / `client_secret` compatibility aliases, and
`Arbor.MCP.Authorization.DiscoveryFlow`. ArborMCP compares this value
byte-for-byte with the issuer in the discovered authorization-server
metadata before resolving or using the secret. A trailing slash, path change,
or any other textual difference is a mismatch; issuer identifiers are not
URL-normalized. A missing issuer fails closed with
`{:pre_registered_credential_issuer_required, discovered_issuer}` and a
mismatch with `{:pre_registered_credential_issuer_mismatch, details}`. The
secret is never sent to another origin. There is no opt-out: set
`credential_issuer` to the exact issuer.

Applications that persist DCR registrations or tokens can provide an encrypted
store or OS-keychain adapter implementing
`Arbor.MCP.Authorization.CredentialStore`:

```elixir
auth: %{
  client_registration: :auto,
  application_type: :native,
  redirect_port: 8080,
  credential_store: {MyApp.MCPCredentialStore, store_state},
  credential_context: "desktop-installation-42"
}
```

`credential_context` is a stable, non-secret local index (the resource URL is
the default). The adapter still stores each registration under the exact
versioned issuer + client-ID key supplied to it. On an authorization-server
change, the new issuer partition misses and ArborMCP performs registration again;
an adapter returning a credential from another issuer is rejected.

Tokens are partitioned by issuer, client ID, resource and/or audience,
subject or client identity, and normalized granted scopes. Access and refresh
tokens never appear in a storage key, and the credential structs redact secret
fields from `Inspect`. ArborMCP intentionally provides no plaintext file adapter.

The default OAuth provider renews an access token with its refresh token,
shortly before the token expires and when the server rejects it, and runs the
full authorization flow only if refreshing fails. A refreshed token is saved
to the configured `:credential_store`.

Old records without an issuer fail with
`{:credential_migration_required, :registration | :token}`. After verifying
the original authorization server out of band, migrate them explicitly with
`CredentialStore.bind_legacy_registration/2` or
`CredentialStore.bind_legacy_token/2`; never use the currently discovered
issuer as an implicit migration value.

### OAuth transaction retention

Every authorization-code flow started by ArborMCP uses a random 256-bit `state`
and PKCE verifier. The returned transaction is registered in a supervised,
node-local single-use store before the authorization URL is returned. Callback
validation consumes state atomically, and code exchange atomically binds the
validated code to the exact redirect URI before making the token request. This
path is shared by legacy and `2026-07-28` MCP sessions.

The default store retains up to 10,000 transaction records for 10 minutes. Both
limits can be adjusted:

```elixir
config :arbor_mcp, Arbor.MCP.Authorization.OAuthTransactionStore,
  ttl_ms: 600_000,
  max_entries: 10_000
```

Do not shorten the TTL below the time a user may reasonably spend in the
browser. Capacity exhaustion fails new flows closed. The built-in loopback flow
is intentionally node-local; a distributed web callback must route back to the
originating node or implement its own strongly consistent end-to-end flow.

For direct use of `Arbor.MCP.Authorization`, preserve the returned transaction and
pass it through validation and redemption:

```elixir
{:ok, authorization_url, transaction} =
  Arbor.MCP.Authorization.start_authorization_flow(config)

{:ok, code} =
  Arbor.MCP.Authorization.validate_authorization_response(callback, transaction)

Arbor.MCP.Authorization.exchange_code_for_token(%{
  code: code,
  code_verifier: transaction.code_verifier,
  client_id: config.client_id,
  redirect_uri: transaction.redirect_uri,
  token_endpoint: config.token_endpoint,
  transaction: transaction
})
```

ArborMCP does not accept caller-supplied state or reserved OAuth fields in
`additional_params`. If a token request has an ambiguous outcome, its code
remains redeemed; restart authorization instead of retrying the code.

## JSON Schema Resource Policy

Tool `inputSchema` / `outputSchema` (DSL: `input_schema` / `output_schema`)
and elicitation `requestedSchema` use the **JSON Schema 2020-12** dialect
(`https://json-schema.org/draft/2020-12/schema`). `$schema` draft identifiers
are metadata; bundled 2020-12 meta-schemas do not require a network request.

Every JSON Schema compiled or validated by ArborMCP passes through one bounded,
fail-closed policy. By default, only local fragment references (`#` and
`#/...`) are accepted. HTTP(S), file, and relative cross-document `$ref` values
are rejected before ExJsonSchema can resolve them, even if the host application
configured ExJsonSchema's global `:remote_schema_resolver`.

The defaults are suitable for protocol schemas and can be tightened or raised
for a trusted application workload:

```elixir
config :arbor_mcp, :json_schema,
  max_schema_bytes: 262_144,
  max_schema_depth: 64,
  max_subschemas: 1_000,
  max_composition_depth: 16,
  resolve_timeout_ms: 1_000,
  validation_timeout_ms: 100
```

`max_subschemas` conservatively counts schema object nodes, including nested
property maps but excluding literal instance data in `const`, `default`, `enum`,
and `examples`. Composition depth counts nesting through `allOf`, `anyOf`,
`oneOf`, `not`, `if`, `then`, and `else`. A zero timeout or limit is valid and
can be used to disable the corresponding work. Invalid values fail closed.

`$schema` draft identifiers are metadata and remain accepted; bundled draft
meta-schemas do not require a network request. Boolean JSON Schemas (`true` and
`false`) are supported.

### Opt-in network references

Keep remote references disabled unless the schema publisher is part of the
application's trust boundary. To opt in, provide a non-empty host allowlist and
increase the outer resolution deadline enough to cover the bounded network
work:

```elixir
config :arbor_mcp, :json_schema,
  resolve_timeout_ms: 10_000,
  network_refs: [
    enabled: true,
    allowed_hosts: ["schemas.example.com", "*.schemas.example.net"],
    trust_partition: "production-schema-publishers",
    allow_http: false,
    max_redirects: 3,
    max_documents: 16,
    max_reference_depth: 8,
    max_response_bytes: 262_144,
    max_decompressed_bytes: 262_144,
    max_aggregate_bytes: 1_048_576,
    dns_timeout_ms: 1_000,
    connect_timeout_ms: 2_000,
    request_timeout_ms: 3_000,
    proxy: :disabled,
    # DER-encoded CAs to trust instead of the OS store (default nil).
    cacerts: nil
  ]
```

The allowlist contains hostnames, not URLs. `*.example.com` matches subdomains
but not `example.com` itself. HTTPS is required unless `allow_http: true` is set;
plain HTTP provides no publisher authentication or integrity and is not
recommended. Redirects from HTTPS to HTTP are rejected even when HTTP was
enabled for an explicitly HTTP reference.

Every request and redirect target is allowlisted, independently DNS-resolved,
checked for public-only IPv4/IPv6 addresses, and connected to an approved IP
while TLS verification and SNI use the original hostname. A mixed DNS answer
containing even one loopback, link-local, private, reserved, or documentation
address is rejected. URI userinfo, compressed responses, and proxies are
rejected. No cookies, authorization headers, or other credentials are sent.

Fetched documents exist only inside one compilation; ArborMCP does not persist or
globally share a remote-schema cache. This is stronger than partitioning a
persistent cache and prevents one tenant or principal from warming another's
schema state. `trust_partition` is hashed in audit logs and establishes the
partition identity for any future cache implementation.

`:dns_resolver` and `:http_client` adapter overrides exist for controlled tests.
Do not replace them in production: doing so replaces the DNS revalidation,
IP-pinned connection, TLS, streaming limit, and deadline enforcement that make
the boundary safe.

## OpenTelemetry Metadata Policy

ArborMCP can carry W3C trace-context values in the MCP `_meta` object without
taking a dependency on an OpenTelemetry SDK or mutating process-global tracing
state. `traceparent` and `tracestate` are validated at every client and server
metadata boundary. Baggage is validated and bounded before filtering, then only
explicitly allowlisted members are retained. The default baggage allowlist is
empty, so baggage is dropped unless the application opts in.

```elixir
config :arbor_mcp, :otel_meta,
  baggage_allowlist: ["tenant.id", "request-id"],
  max_total_bytes: 9_216,
  max_baggage_bytes: 8_192,
  max_baggage_members: 64
```

The fixed `tracestate` limits are 512 bytes and 32 unique members. Configured
byte limits cannot exceed 65,536 bytes, and baggage member/allowlist counts
cannot exceed 64. Invalid configuration or malformed metadata fails closed.
ArborMCP currently accepts the W3C version `00` `traceparent` wire format; values
must use lowercase hexadecimal and non-zero trace and parent identifiers.

Attach a connection-level context to all modern client requests:

```elixir
Arbor.MCP.Client.start_link(
  transport: :http,
  url: "https://api.example.com/mcp",
  trace_context: %{
    traceparent: "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
    tracestate: "vendor=opaque",
    baggage: "tenant.id=acme,secret=discarded"
  }
)
```

Per-request values may also be supplied in the request's `_meta`; the explicit
client `:trace_context` wins when both sources contain the same field. On the
server, handlers receive the sanitized map as
`Arbor.MCP.Server.RequestContext.trace_context`. Notification and result metadata
go through the same policy.

Allowlist only low-cardinality routing or correlation fields. Do not propagate
credentials, authorization tokens, personal data, or other secrets as baggage.

## Tasks Extension

See the separate
[extension support and test matrix](https://github.com/trust-arbor/arbor_mcp/blob/master/docs/MCP_COVERAGE_MATRIX.md#mcp-extensions)
for published targets, external conformance evidence and implementation limits.
Modern peer tasks may return a required `ttlMs: null`; the bundled store still
requires a finite retention TTL. Task input-request keys must be unique for the
task's lifetime. Reuse returns `{:error, :invalid_transition}`, and retained key
history counts toward the store's existing entry and total byte limits.
Use string input IDs; keys that encode to the same JSON string share one ID.
Completing, failing or cancelling a waiting task discards obsolete input data.

Modern Tasks is an explicit extension, not the experimental `tasks` capability
from MCP 2025-11-25. A modern client opts in on every request by adding
`io.modelcontextprotocol/tasks` to its configured capabilities:

```elixir
task_capabilities =
  Arbor.MCP.Tasks.Extension.put_capability(%{
    "elicitation" => %{"form" => %{}}
  })

Arbor.MCP.Client.start_link(
  transport: :http,
  url: "https://api.example.com/mcp",
  capabilities: task_capabilities
)
```

After a `tools/call` returns `resultType: "task"`, use
`Arbor.MCP.Client.get_task/3`, `update_task/4`, and `cancel_task/3`. The client
rejects task results unless the extension was configured, and validates the
task handle before returning it to application code.

A server must advertise the same extension from `server/discover` only when it
has configured an appropriate task store. The bundled node-local store is
enabled in a Handler with `tasks: :store`; ArborMCP then adds the extension to
discovery automatically:

```elixir
defmodule MyServer do
  use Arbor.MCP.Server.Handler, tasks: :store

  @impl Arbor.MCP.Server.Handler
  def handle_call_tool("long_deploy", arguments, state) do
    Arbor.MCP.Tasks.Server.create(
      "long_deploy",
      arguments,
      state,
      __task_store_options__()
    )
  end
end
```

Handlers without `tasks: :store` do not gain this capability. A custom task
backend that overrides the task callbacks may advertise the extension
explicitly through `:server_capabilities` or `__server_capabilities__/0` after
it has implemented equivalent durability and ownership checks.

The injected modern `handle_task_get/2`, `handle_task_update/3`, and
`handle_task_cancel/2` callbacks use `Arbor.MCP.Tasks`. Existing callbacks remain
overridable, and legacy task methods are unchanged unless the application
implements them explicitly. `Arbor.MCP.Tasks.Server.create/4` inserts the task
synchronously and returns a handle only after `tasks/get` can read it.

`Arbor.MCP.Tasks.Store.ETS` is bounded and atomic on one node. Its entries
survive client reconnects, connection failures and callback-worker failures
while the actual store process remains alive. A Runtime owns an unnamed store
in its service cohort by default; a cohort or whole-root replacement discards
that in-memory task state. An explicitly supervised standalone store has its
own process lifetime. Neither form persists entries across a store process or
node restart.

Configure a Runtime's task adapter and limits on its service descriptor:

```elixir
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyServer,
   handler_args: [],
   services: [
     tasks: [
       options: [
         max_tasks: 10_000,
         max_ttl_ms: 2_592_000_000,
         max_entry_bytes: 1_000_000,
         max_retained_bytes: 8_000_000
       ]
     ]
   ]}
]
```

These are store limits, not a whole-VM memory guarantee. The v2 application no
longer starts `Tasks.Store.ETS` automatically or reads limits from
`config :arbor_mcp, Arbor.MCP.Tasks.Store.ETS`. Supply limits as child options
when supervising a standalone store. The retained application `:task_store`
selector and Handler `:task_store`/`:task_store_opts` apply to explicitly
supervised standalone calls; they do not select or override the task service
of a Runtime callback.

For stronger durability, select a custom adapter in the Runtime descriptor,
for example `tasks: [adapter: MyApp.Tasks.PostgresStore, options: [repo: MyApp.Repo]]`.
The `Arbor.MCP.Tasks.Store` behaviour alone is insufficient for a Runtime
adapter: an owned adapter must declare `bounded_startup: 1`, register before
blocking initialization, and provide bounded native startup. Runtime task
adapters also declare `bounded_operations: 1`, implement
`runtime_service_binding/2` and `operate/4`, reserve operations before payload
publication and recheck the supplied authority immediately before mutation.
A borrowed descriptor additionally needs the explicit live `:server` and
stable `:namespace` contract; the Runtime never stops that borrowed backend.
See [native store bounds](STORAGE.md).

The store binds each task to the current request's principal, tenant, and
endpoint. Before starting work outside a request callback, capture both the
logical service reference and non-secret owner, then pass them to storage calls:

```elixir
{:ok, task_service} = Arbor.MCP.Server.Runtime.service(:tasks)
owner = Arbor.MCP.Tasks.owner()

# Retain these values in application-owned work outside the callback:
{:ok, task} =
  Arbor.MCP.Tasks.complete(task_id, result,
    service: task_service,
    owner: owner,
    notify: false
  )
```

The retained service reference and owner permit storage addressing and
authorization; they do not recreate the original callback's publication Origin.
Successful creates and wire-visible transitions attempt asynchronous full-state
`notifications/tasks` publication when `notify: true` (the default), but their
stored success result does not prove publication acceptance or stream delivery.
Runtime publication requires an authentic current callback Origin and the
matching subscription service, generation, scope and original cutoff. Public
options cannot supply a caller-authored Origin. Work outside that callback must
own publication separately; `notify: false` makes that choice explicit.
Standalone calls retain the `subscription_registry: registry` selector for an
explicitly supervised registry. A missing/retired origin, pressure or subsequent
source retirement can prevent notification delivery without undoing a stored
transition.

The host application still owns worker execution and recovery. Store adapters
own persistence, atomicity across serving nodes, authorization binding, and
expiry. Do not advertise the extension when the configured store cannot meet
the deployment's durability requirements.

`Arbor.MCP.Tasks.Task.to_map/1` retains the legacy 2025-11-25 keys.
`to_map/2` with `:modern` or `"2026-07-28"` emits `ttlMs`,
`pollIntervalMs`, `inputRequests`, and `error` without removing the public 1.x
struct aliases. `tasks/list`, `tasks/result`, and
`notifications/tasks/status` remain legacy-only.

## Client Configuration

You can pass options directly to `Arbor.MCP.Client.start_link/1`:

```elixir
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :http,
    url: "https://api.example.com/mcp",
    protocol_mode: :prefer_modern,
    use_sse: true,
    request_timeout: 30_000
  )
```

Or build a reusable config with `Arbor.MCP.ClientConfig`:

```elixir
config =
  Arbor.MCP.ClientConfig.new(:production)
  |> Arbor.MCP.ClientConfig.put_transport(:http, url: "https://api.example.com/mcp")
  |> Arbor.MCP.ClientConfig.put_auth(:bearer, token: System.fetch_env!("MCP_TOKEN"))
  |> Arbor.MCP.ClientConfig.put_retry_policy(max_attempts: 3, base_interval: 500)

{:ok, client} = Arbor.MCP.Client.connect(config)
```

`Arbor.MCP.Client.connect/2` also accepts a URL string, a `{transport, opts}` tuple, or
a list of those specs. A list is still accepted in v2, but only the
first spec is used. Remaining specs are ignored. This is not a failover.

## stdio

```elixir
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :stdio,
    command: ["node", "server.js"],
    protocol_mode: :prefer_modern,
    cd: "/path/to/project",
    env: [{"NODE_ENV", "production"}],
    timeout: 30_000
  )
```

Supported options:

- `:command`
- `:cd`
- `:env`
- `:environment_policy` (`:isolated` by default; `:inherit` is an explicit
  compatibility opt-in)
- `:process_group` (`false` by default): stop the server's whole process
  group, not only the process the port started
- `:timeout`

The isolated policy passes a small runtime baseline and the explicitly supplied
`:env` entries. It prevents unrelated API, cloud, and session credentials from
being inherited by a third-party MCP subprocess; it does not provide a
filesystem or network sandbox.

The command is resolved against the `PATH` the child sees. When the VM runs as
an OTP release, the release's own directories (under `RELEASE_ROOT`) are
dropped from the inherited `PATH`, so a server that is itself an Erlang or
Elixir program finds the host's `erl` rather than the release's.

Set `process_group: true` for a server that starts processes of its own (a
launcher or shell script that spawns the real server, a server that forks
workers): closing the connection then signals the server and everything it
started in its process group, instead of the one process the port started.

## Streamable HTTP

```elixir
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :http,
    url: "https://api.example.com/mcp",
    protocol_mode: :prefer_modern,
    use_sse: true,
    headers: [{"Authorization", "Bearer #{token}"}],
    request_timeout: 30_000,
    stream_handshake_timeout: 15_000,
    stream_idle_timeout: 60_000,
    max_retry_delay: 60_000,
    dns_timeout_ms: 1_000,
    max_request_bytes: 8_388_608,
    max_response_bytes: 8_388_608,
    max_stream_buffer_bytes: 1_048_576
  )
```

Supported options include:

- `:url`
- `:endpoint`
- `:headers`
- `:protocol_mode`
- `:use_sse`
- `:session_id`
- `:protocol_version`
- `:timeout`
- `:request_timeout`
- `:stream_handshake_timeout`
- `:stream_idle_timeout`
- `:max_retry_delay`
- `:dns_timeout_ms` (DNS lookup deadline; defaults to `1_000`)
- `:dns_resolver` (custom resolver for controlled testing)
- `:allowed_private_hosts` (exact internal hostnames allowed to resolve to
  RFC 1918/IPv6 ULA addresses; no wildcards)
- `:max_request_bytes`
- `:max_response_bytes` (a JSON response, or the events of an SSE response
  that aren't handed to the client as they arrive)
- `:max_stream_buffer_bytes` (maximum delimiter-free/incomplete SSE data)
- `:security`
- `:auth`
- `:auth_provider`

Every POST, GET/SSE, retry, and DELETE resolves the destination, validates the
entire answer set, and pins the connection to an approved address. The original
hostname remains the Host/SNI/certificate name. Public destinations are allowed
by default, as are literal/named loopback destinations for local MCP servers.
Internal destinations require an exact `:allowed_private_hosts` entry;
link-local, reserved, and mixed public/private answers remain forbidden.

`use_sse` controls the legacy standalone GET stream. It may remain `true` on a
dual-era client: once `server/discover` succeeds, ArborMCP disables that stream,
clears legacy session state, and uses JSON or POST-owned SSE for each modern
request. `subscriptions/listen` opens its own POST response stream.

A modern request never runs in the client process, so concurrent calls
through one client don't wait for each other, and the client keeps answering
other calls while one runs. An ordinary request POSTs from its own task, at
most `:max_client_workers` (default `256`) at a time; one with a progress
token or an `io.modelcontextprotocol/logLevel` gets its own request stream.
The caller's timeout bounds the request either way, and a request that times
out or is cancelled has its connection closed. A 401 or 403 is answered in
the client process, one challenge at a time across requests, and the
request's task or stream then sends it again with the new token. The
`:auth_provider` answers it; without one, an ordinary request's challenge
runs the OAuth flow there, and a request stream's fails its request.

Each request carries the token the `:auth_provider`'s `get_token/1` gives
for it. When that returns `{:error, reason}`, the request is refused before
anything is sent, neither with the provider's earlier token nor without one,
and fails with `{:auth_provider_token_failed, provider, reason}`, which
`Arbor.MCP.Client.delivery_outcome/1` reports as `:not_sent`. `reason` is
kept only when it is an atom. `{:ok, nil, state}` sends the request without
an `Authorization` header. The provider owns that header: one set through
`:headers` or `:security` is dropped when the transport connects, with a
warning, and never sent alongside the provider. See
`Arbor.MCP.Authorization.Provider` for the details.

A request stream whose connection never opens (the connection is refused,
or the address doesn't resolve or isn't permitted) fails at once, as not
sent and with the reason an ordinary request reports, and isn't reissued
under `:http_stream_retry`. A stream that breaks after it opened is
reissued as before.

### TLS trust store

Outbound HTTPS verifies peers against the operating system's trust store
unless you pass certificates yourself, so CAs installed on the host, such as a
private or corporate CA, are trusted automatically. This covers this transport,
the legacy HTTP+SSE transport, the OAuth HTTP boundary, OAuth metadata fetches
(protected resource metadata, OIDC discovery, client ID metadata and JWKS), and
remote JSON Schema fetches. The end of this section shows how to pass
certificates to each.

Loading that store can stall: on macOS it runs `/usr/bin/security`, which can
hang on the keychain, for example while the session is locked. ArborMCP loads it
with a deadline. If the load stalls, fails, or finds no certificates, ArborMCP
**fails closed** by default: HTTPS requests return
`{:error, {:trust_store_unavailable, reason}}` (OAuth requests return their
usual request error), an error is logged, and a
`[:arbor_mcp, :cacerts, :os_load, :failed]` telemetry event is emitted. The
failure is cached briefly so requests fail immediately instead of each waiting
out the deadline, and the load is retried after that.

```elixir
config :arbor_mcp, :cacerts,
  # Deadline for loading the OS trust store (default 5_000 ms). Once loaded,
  # the store is cached for the life of the VM.
  os_timeout_ms: 5_000,
  # How long a failed load is cached before the next attempt (default 30_000).
  failure_ttl_ms: 30_000,
  # :none (default) fails closed. :castore trusts the castore bundle instead;
  # see below before enabling it.
  fallback: :none,
  # With fallback: :castore, how often to retry the OS store in the background
  # (default 5 min). Arbor.MCP switches back as soon as it loads.
  refresh_interval_ms: 300_000
```

`fallback: :castore` keeps HTTPS working through a stall by trusting the
Mozilla-derived bundle from the [`castore`](https://hex.pm/packages/castore)
package. It is opt-in because it changes which CAs are trusted, and anyone
able to make the OS store unavailable can force that change:

- CAs installed only in the OS store (private or corporate CAs) stop being
  trusted, and CAs the OS has distrusted but the bundle version still
  contains become trusted again.
- The bundle comes from a dependency, so its integrity depends on your
  supply chain. Review `castore` updates like code changes; `mix.lock`
  checksums protect only versions you have already locked.

Enable it only if availability matters more than those risks, and alert on
the `:os_load, :failed` telemetry event, which reports `fallback: :castore`
whenever the switch happens.

To trust a fixed set of CAs instead, pass DER-encoded certificates. For
example, to always use the `castore` bundle:

```elixir
castore_certs =
  for {:Certificate, der, _} <- :public_key.pem_decode(File.read!(CAStore.file_path())),
      do: der

# The HTTP transport:
Arbor.MCP.Client.start_link(
  transport: :http,
  url: "https://api.example.com/mcp",
  security: %{tls: %{cacerts: castore_certs}}
)

# The legacy HTTP+SSE transport takes the same TLS settings:
Arbor.MCP.Client.start_link(
  transport: :sse,
  url: "https://api.example.com",
  security: %{tls: %{cacerts: castore_certs}}
)

# The OAuth HTTP boundary (token, registration and authorization requests):
config :arbor_mcp, :oauth_http, cacerts: castore_certs

# OAuth metadata fetches (protected resource metadata, OIDC discovery, client
# ID metadata and JWKS), or per flow under metadata_fetch: [...]:
config :arbor_mcp, :oauth_metadata_fetch, cacerts: castore_certs

# Remote JSON Schema references (with the rest of "Opt-in network references"):
config :arbor_mcp, :json_schema,
  network_refs: [enabled: true, allowed_hosts: ["schemas.example.com"], cacerts: castore_certs]
```

A fixed bundle does not change when the OS store is updated, so a distrusted
CA stays trusted until you update it. Prefer the default unless you need the
same trust set on every host.

## BEAM-Local

```elixir
{:ok, server} = MyServer.start_link(transport: :beam)  # works when using DSL; otherwise use HandlerServer.start_link(handler: MyServer, ...)

{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :beam,
    server: server,
    timeout: 5_000
  )
```

`transport: :beam` is local to the current VM and requires a server PID. Keep any
pooling, service discovery, or process selection in your application layer.

## Server Configuration

Servers (DSL or raw handlers) can be started with:

```elixir
MyServer.start_link(transport: :beam, protocol_mode: :prefer_legacy)
MyServer.start_link(transport: :stdio, protocol_mode: :prefer_legacy)
MyServer.start_link(transport: :http, port: 4000, protocol_mode: :prefer_legacy)

# For a raw handler module (no DSL):
Arbor.MCP.Server.HandlerServer.start_link(handler: MyHandler, transport: :beam)
# or the convenience:
Arbor.MCP.start_server(handler: MyHandler, transport: :stdio)
```

`HandlerServer`-based BEAM/test servers and stdio servers retain request IDs for
the connection's protocol lifetime so a client cannot execute the same
JSON-RPC request ID twice. The retained set is bounded to 10,000 IDs by
default; set `max_request_ids: positive_integer` on server startup to choose a
deployment-specific fail-closed bound.

Phoenix/Plug applications usually mount `Arbor.MCP.HttpPlug`:

```elixir
# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   protocol_mode: :prefer_legacy,
   request_timeout_ms: 10_000}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
forward "/mcp", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  protocol_mode: :prefer_legacy,
  cors_enabled: true
```

The Runtime owns the handler and initializes it once with `:handler_args`.
Configure its work deadline with `:request_timeout_ms`; the retired mount
`:handler_call_timeout` raises a configuration error. Handler/DSL metadata owns
server identity. Client-side `:timeout`, `:request_timeout`,
`:stream_handshake_timeout`, and `:stream_idle_timeout` remain separate settings.

The MCP 2024-11-05 HTTP+SSE transport is deprecated and disabled by default.
Version 2 servers select it with `legacy_http_sse: true`. The old server
constructor aliases `sse_enabled` and `use_sse` are rejected; the HTTP client's
separate `use_sse` option remains supported. Optional `legacy_http_sse_path` and
`legacy_http_sse_post_path` settings default to `/sse` and `/message`.
Neither dual-era preference mode enables this transport. `:modern_only`
disables it even when the compatibility option is present; retired aliases
remain invalid configuration.

### OAuth protected-resource metadata

When `oauth_enabled: true`, `Arbor.MCP.HttpPlug` requires the canonical HTTPS
resource identifier and at least one HTTPS authorization-server issuer. Mount
the plug so the RFC 9728 path-specific metadata URL is reachable:

```elixir
# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
forward "/", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  path: "/mcp",
  oauth_enabled: true,
  resource: "https://mcp.example.com/mcp",
  authorization_servers: ["https://auth.example.com"],
  auth_config: %{
    introspection_endpoint: "https://auth.example.com/introspect",
    client_id: System.fetch_env!("MCP_RESOURCE_CLIENT_ID"),
    client_secret: System.fetch_env!("MCP_RESOURCE_CLIENT_SECRET"),
    expected_issuer: "https://auth.example.com",
    expected_audience: "https://mcp.example.com/mcp"
  }
```

This serves `/.well-known/oauth-protected-resource/mcp`; bearer challenges
point clients to that metadata document. Custom MCP methods also need an
explicit `:scope_mapper` returning a non-empty list of scopes. Unmapped or
invalid policies are denied rather than sharing a catch-all scope.

The resource server authenticates to introspection with
`:client_secret_basic` by default; `:client_secret_post` is available through
`:introspection_auth_method`. An active token is still rejected unless its
issuer, audience/resource, `exp`, and optional `nbf` satisfy this configuration.
Only migration deployments should use `legacy_unbound_tokens: true`.

When the authorization server issues JWT access tokens (RFC 9068), the server
can check them locally against its published keys instead of introspecting
each one:

```elixir
auth_config: %{
  jwks_uri: "https://auth.example.com/.well-known/jwks.json",
  expected_issuer: "https://auth.example.com",
  expected_audience: "https://mcp.example.com/mcp"
}
```

`Arbor.MCP.Authorization.JWTVerifier` checks the signature with an asymmetric
algorithm (RSA, RSA-PSS or ECDSA; never `none` or a shared secret) and a `typ`
of `at+jwt` or `JWT`; the guard then checks the issuer, audience, `exp`, `nbf`
and scopes as for an introspected token, reading a `scp` claim as the scopes.
The key set is fetched through the same hardened client as OAuth metadata,
kept for ten minutes, and fetched again for a token its keys don't verify, in
case they rotated; no set is fetched more than once a minute, whether the last
try worked or failed. If fetching fails, the last set is used for up to an
hour. Tune these, or require `typ: at+jwt` as RFC 9068 asks, under `:jwt`, for
example `jwt: [require_at_jwt_typ: true, jwks_cache_ttl_ms: 300_000]`. A `JWT`
typ is accepted by default because many authorization servers (Azure AD and
Keycloak among them) still issue it, as C#'s JWT bearer handler and jose do.
Two checks keep an ID token from passing for an access token: the required
audience, which for an ID token is the client, and, through `Arbor.MCP.HttpPlug`,
the scopes every method requires, which ID tokens don't carry. If you call
`Arbor.MCP.Authorization.ServerGuard.authorize/3` yourself with no required
scopes, and your expected audience is the client's own id (as some providers
issue for an app's own API), set `require_at_jwt_typ: true` if your provider
issues `at+jwt`, or require a scope.

Any other check plugs in as an `Arbor.MCP.Authorization.TokenVerifier`, as with
the TypeScript SDK's `OAuthTokenVerifier`: `token_verifier: {MyApp.Verifier,
opts}`. Either way the issuer and audience/resource must be configured, the
client credentials for introspection aren't needed, and
`legacy_unbound_tokens` isn't accepted. A configuration naming both an
introspection endpoint and a verifier is refused.

### Session storage

HTTP Runtimes that support legacy sessions create their own session service.
Its defaults differ from the old standalone `SessionManager` configuration:

| Runtime service option | Default | Scope |
| --- | --- | --- |
| `max_sessions` | 128 | Sessions in the service |
| `max_request_ids` | 1,024 | Retained IDs across the service |
| `max_request_ids_per_session` | 128 | Retained IDs in one session |
| `max_request_id_bytes` | 65,536 | Aggregate retained ID bytes |
| `max_events` | 1,024 | Replay events across the service |
| `max_events_per_session` | 128 | Replay events in one session |
| `max_event_bytes` | 65,536 | One encoded replay event |
| `max_replay_bytes` | 1,000,000 | Aggregate replay bytes |
| `max_replay_bytes_per_session` | 262,144 | Replay bytes in one session |
| `session_ttl_ms` | 3,600,000 | Idle session lifetime in milliseconds |

Set limits through the HTTP Runtime's `services:` descriptor. This example
chooses a smaller session population with a larger per-session ID allowance:

```elixir
{Arbor.MCP.Server.Runtime,
 handler: MyApp.MCPServer,
 transport: :mounted_http,
 services: [
   sessions: [
     options: [
       max_sessions: 64,
       max_request_ids: 5_000,
       max_request_ids_per_session: 500,
       max_request_id_bytes: 262_144,
       session_ttl_ms: 900_000
     ]
   ]
 ]}
```

The aggregate ID/count/byte bounds still apply when an individual session is
below its own limit. `session_ttl_seconds` belongs to the standalone API and
does not configure this Runtime service. Metadata and replay-page bounds also
apply; runtime session storage currently uses ETS.

At capacity, new session allocation returns HTTP `503` with `Retry-After`.
Exhausted request-ID capacity fails closed with HTTP `429`; duplicates return
JSON-RPC `Invalid Request`. Retired/expired sessions reclaim their retained IDs
and replay data. Plan session rotation for long-lived clients instead of assuming
that completing a request frees its duplicate-execution record.

Replay retention rejects oversized events. Notification append may evict old
events to satisfy per-session limits. Prepared response publication instead
reserves retained and pending capacity before state commit and can fail closed
at capacity. Aggregate bounds apply to both paths. A requested event may have
expired or been evicted before a reconnect. See the
[transport guide](TRANSPORT_GUIDE.md) for legacy replay behavior.

## Multi Round-Trip Requests (MCP 2026-07-28)

MRTR lets `tools/call`, `resources/read`, and `prompts/get` pause for client
elicitation, sampling, or roots input. Configure a runtime AES-256 key ring and
declare `mrtr: true` so server startup validates it:

```elixir
# runtime.exs — load the secret from your runtime secret manager/environment.
key = System.fetch_env!("MCP_REQUEST_STATE_KEY") |> Base.decode64!()

config :arbor_mcp, :request_state,
  active_key_id: "2026-08",
  keys: %{"2026-08" => key},
  ttl_seconds: 300,
  max_ttl_seconds: 900,
  clock_skew_seconds: 30,
  max_json_bytes: 32_768,
  max_token_bytes: 65_536
```

`max_json_bytes` bounds the entire encoded seal payload, including application
state, the request binding, and envelope metadata. `max_token_bytes` bounds
sealed tokens both when creating and receiving them. A gateway that nests an
upstream token in its own application state may need to raise both limits:
a permitted 64 KiB upstream token cannot fit in the default 32 KiB payload,
and the binding, metadata, encoding and encryption add overhead. These
limits do not change the Runtime's request/output byte budgets.

Put `mrtr: true` on the Runtime child specification, for every transport,
including `:mounted_http`. The Runtime validates the key ring before starting
the handler. Set `request_state: [...]` there for a per-Runtime ring, or use
the application configuration above; a per-Runtime ring reaches every MRTR
dispatch. `HttpPlug.init/1` does not read the ring, so a named mount can be
compiled before runtime configuration is loaded.

**BREAKING:** Runtime constructors reject unknown option names with
`{:error, {:unknown_runtime_options, keys}}` instead of silently dropping
them. Correct misspelled or misplaced options when upgrading. HTTP listener
settings still belong under `http:`; handler/stdio wrappers retain their own
edge options while forwarding only Runtime options.

For a rolling rotation, first distribute `%{"old" => old_key, "new" =>
new_key}` to every node with `active_key_id: "old"`; then roll only
`active_key_id` to `"new"`; finally remove `"old"` after the maximum token TTL
plus clock skew. Install each complete key-ring snapshot atomically. Use
`revoked_key_ids: ["old"]` for emergency invalidation, accepting that any
in-flight token sealed by that key must restart.

```elixir
MyServer.start_link(
  transport: :stdio,
  protocol_mode: :modern_only,
  mrtr: true
)
```

Handlers can return either MRTR tuple, or use the DSL builder:

```elixir
{:input_required, input_requests, state}
{:input_required, input_requests, application_request_state, state}

ToolResult.input_required(input_requests, %{"workflowStep" => 1})
```

On the retry, unchanged callback arities read verified data from
`Arbor.MCP.Server.Context.input_responses/0` and
`Arbor.MCP.Server.Context.request_state/0`. Application request state must be JSON
encodable and is size-bounded before encryption.

Client operation options default to 8 rounds, 16 input requests per round, and
1 MiB of serialized MRTR input/output. Override them with
`:max_mrtr_rounds`, `:max_input_requests`, and `:max_mrtr_bytes`. One overall
`:timeout` covers all rounds. A client that forwards requests for another
client answers the rounds itself instead; see
[Forwarding clients](#forwarding-clients-mcp-2026-07-28).

Input callbacks run sequentially in deterministic request-ID order by default.
A stateless client handler can explicitly opt into bounded parallel dispatch by
implementing `mrtr_input_concurrency/0` and returning an integer from 2 through
16. Every parallel callback receives the same handler state and must return it
unchanged; ArborMCP rejects a parallel callback that attempts to update the state.

For resumptions that may cause side effects, enable atomic single-use
enforcement:

```elixir
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyServer,
   handler_args: [],
   transport: :mounted_http,
   mrtr: true,
   services: [replay_cache: []],
   require_replay_protection: true}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router, borrow the Runtime and require its replay service:
forward "/mcp", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  require_replay_protection: true
```

The bundled cache is node-local. Clustered deployments must implement
`Arbor.MCP.Server.ReplayCache` over a shared, strongly consistent store. Without a
replay cache, verified retry context explicitly reports
`delivery_semantics: :at_least_once`.

HTTP deployments may provide `:principal_id` and `:tenant_id` as strings or
resolver functions. OAuth token `sub` and `tenant_id` claims are used by
default when available; these identities are authenticated into the sealed
state without embedding bearer tokens. A token without `sub` is refused unless
the host resolves `:principal_id` itself, or sets `client_principals: true`
because its authorization server leaves `sub` out only of client-credentials
tokens; those then run as `client:<client_id>`, and a token whose `sub` starts
with `client:` is refused. See "Principals" in `Arbor.MCP.HttpPlug`.

## Forwarding clients (MCP 2026-07-28)

A client that forwards requests for another client, such as a gateway in
front of MCP servers, cannot answer a server's input requests with its own
handler: the downstream client has to answer them, and the server has to
choose them from what that client declared. These request options on
`Arbor.MCP.Client.call_tool/4`, `read_resource/3` and `get_prompt/4` leave
each MRTR round to the caller. A request that doesn't set them is unchanged,
and `nil` leaves an option unset, so values received from downstream can be
passed through without filtering them first.

| Option | Effect |
|---|---|
| `mrtr: :manual` | Returns an `input_required` round as `{:input_required, %{input_requests: requests, request_state: state, meta: meta}}` instead of answering it with the client handler. `:auto`, the default, keeps automatic MRTR. |
| `input_responses:`, `request_state:` | With `mrtr: :manual`, continue the call: they become the next round's `inputResponses` and `requestState`. Valid for `tools/call`, `resources/read` and `prompts/get`. |
| `client_capabilities:` | Replaces the client's start capabilities in this request's `_meta`, so the server chooses its input requests, and anything else it bases on capabilities, from what the downstream client declared. On `tools/call`, `resources/read` and `prompts/get` it needs `mrtr: :manual`; other requests, such as `list_tools/2` or `complete/4`, take it on its own. |

`{:input_required, ...}` is distinct from `{:ok, ...}` because the call isn't
finished. `input_requests` maps each input request id to the request as the
server sent it (`"method"` and `"params"`), and is empty when the server sent
only a request state. `request_state` is the server's opaque string and
`meta` the round's `_meta` object, each `nil` when the server sent none.
Both formats return the same value.

Before it returns a round, the client checks it as automatic MRTR checks one
before calling the handler: its shape, `:max_input_requests`,
`:max_mrtr_bytes`, and that each input request needs only capabilities the
request declared, with `client_capabilities:` or at start. A round that
fails returns the `{:error, %Arbor.MCP.Error.ProtocolError{}}` automatic MRTR
would return, for example `-32021` for an undeclared capability. The byte
limit counts the round's `_meta`, which must be an object if present.
`:max_mrtr_rounds` doesn't apply, because the caller runs the rounds and
should bound them itself.

`input_responses:` must map input request ids to objects, and each object is
validated, as it will go out on the wire, against the MCP 2026-07-28 schema's
results for input requests: `ElicitResult`, `CreateMessageResult` or
`ListRootsResult`, with everything they reference (content blocks, roots and
so on). The client keeps nothing between rounds, so it can't tell which input
request an id answered: a response that validates against any one of the
three passes. A response that matches none returns a `ValidationError` naming
its id, never its content. The responses are held to `:max_mrtr_bytes` too.

A gateway built on `Arbor.MCP.Server.Handler` can hand the upstream round to
its downstream client as its own `input_required`, keeping the upstream
`requestState` and progress token in its own sealed request state. The
upstream call runs in a task, with `progress_to:` set to the callback's
process, which relays the progress, because `Arbor.MCP.Server.Context`
belongs to that process:

```elixir
alias Arbor.MCP.Server.Context

@impl true
def handle_call_tool(name, arguments, state) do
  sealed = Context.request_state() || %{}
  # One upstream progress token for every round of this call.
  token = sealed["token"] || "gateway-" <> Integer.to_string(System.unique_integer([:positive]))
  callback = self()

  opts = [
    mrtr: :manual,
    # What the downstream client declared for this request.
    client_capabilities: Context.current().client_capabilities,
    # nil on the first round; the downstream answers on its retry.
    input_responses: Context.input_responses(),
    request_state: sealed["upstream"],
    progress_token: token,
    progress_to: callback,
    format: :map
  ]

  task = Task.async(fn -> Arbor.MCP.Client.call_tool(state.upstream, name, arguments, opts) end)

  case relay_progress(task, state.upstream, token) do
    {:input_required, %{input_requests: requests, request_state: upstream}} ->
      {:input_required, requests, %{"upstream" => upstream, "token" => token}, state}

    {:ok, result} ->
      {:ok, result, state}

    {:error, reason} ->
      {:error, reason, state}
  end
end

defp relay_progress(%Task{ref: ref} = task, upstream, token) do
  receive do
    {:arbor_mcp_progress, ^upstream, ^token, %{"progress" => progress} = params} ->
      _ = Context.report_progress(progress, params["total"], params["message"])
      relay_progress(task, upstream, token)

    {^ref, result} ->
      Process.demonitor(ref, [:flush])
      result
  end
end
```

The downstream client retries with the same arguments and capabilities and
answers the same input request ids, so the gateway's upstream retry repeats
the upstream request, token included, as the next paragraph requires.
`Context.report_progress/3` reports against the downstream request's own
token, and does nothing when the downstream client sent none. A legacy
downstream client works too: the gateway's server sends it the input
requests as server-to-client requests and calls the callback again with the
answers.

Every round of one call carries the same request apart from
`input_responses:` and `request_state:`: the same arguments,
`client_capabilities:`, `:meta` and `:progress_token`. An arbor_mcp server
binds its `requestState` to the request's params, `_meta` included apart from
its `progressToken`, and to the capabilities the request declared, and
rejects a round that differs with `-32602` and the reason
`request_state_binding_mismatch`. The progress token stays out because every
round is a new request and a client may give each one its own token, as the
TypeScript SDK does. Another server may bind all of `_meta`, so a gateway that
sets its own upstream progress token still keeps it for all rounds of the
call.
`mrtr: :manual` with `reset_timeout_on_progress: true` or `progress_to:`
needs a `:progress_token` (or `"progressToken"` in `:meta`), and returns a
`ValidationError` without one: the token the client would add differs on
every round. `read_resource/3` takes no progress token, so a manual read
can't combine with either.

`progress_to: pid` sends the request's progress to `pid` as
`{:arbor_mcp_progress, client, progress_token, params}`, alongside the client
handler, until the call returns. A dead `pid` misses the updates without
failing the request. Use connection-unique upstream tokens, as the example
does: a token a recently settled request carried reaches no target for a
second. See "Progress to another process" in the
[Protocol Guide](PROTOCOL_GUIDE.md#progress-to-another-process).

`input_responses:` and `request_state:` without `mrtr: :manual`,
`client_capabilities:` without it on a request that can return
`input_required`, and any malformed value, a struct where an object belongs
included, return `{:error, %Arbor.MCP.Error.ValidationError{}}` before
anything is sent.
Automatic MRTR would answer a round chosen for capabilities the client's own
handler may not have; a request that can't pause has no round to answer, so
it may declare any capabilities. On a connection that settled on a legacy revision,
where capabilities were fixed at `initialize` and there is no MRTR, these
options return a `ValidationError` too. `mrtr: :manual` alone is accepted
there and changes nothing: a legacy server asks for input with
server-to-client requests such as `elicitation/create`, which the client
handler answers. A validation error leaves out the input responses and the
request state, which may hold a user's answers or a resumable token.

`client_capabilities:` applies to the request it is passed with. The
client's own checks follow its start capabilities: which extension result
types it accepts, such as Tasks results, and what automatic MRTR answers.

A request with `client_capabilities:`, `input_responses:`, `request_state:`
or `mrtr: :manual` neither reads nor fills the response cache, whatever
`:cache_mode` says. Its answer belongs to one downstream client, and the
cache to the client's own callers: an answer chosen for the downstream
client's capabilities must not reach them, and theirs must not answer it.

A manual round reports the events automatic MRTR reports, with
`mode: :manual` in their metadata where automatic rounds carry
`mode: :auto`. `[:arbor_mcp, :client, :mrtr, :round]` with
`%{round: 1, input_requests: count}` marks a round handed to the caller (each
call hands over at most one; the caller counts the rounds of a forwarded
call). `[:arbor_mcp, :client, :mrtr, :failure]` with `%{round: 0}` and a
`reason` class (`:missing_capability`, `:protocol_error` or `:timeout`) marks
a round that failed its checks. Like every MRTR event, they carry only the
method and those classes, never input requests, responses, request state or
`_meta`.

## Modern subscriptions (MCP 2026-07-28)

Open an immutable notification stream with `Arbor.MCP.Client.listen/3`. The call
returns only after `notifications/subscriptions/acknowledged`; events are sent
to the subscribing process with the acknowledged subscription reference:

```elixir
{:ok, subscription} =
  Arbor.MCP.Client.listen(client, %{
    "toolsListChanged" => true,
    "resourceSubscriptions" => ["file:///project/config.json"],
    "taskIds" => [task_id]
  })

receive do
  {:ex_mcp_subscription, ^subscription, method, params} ->
    handle_notification(method, params)
end

:ok = Arbor.MCP.Client.Subscription.cancel(subscription)
```

`taskIds` is defined by the `io.modelcontextprotocol/tasks` extension. The
client must declare that extension in its configured capabilities. Servers
using `tasks: :store` automatically authorize every requested ID against the
same principal, tenant, endpoint, and task store used by `tasks/get`; IDs that
are missing or not authorized are omitted from the acknowledged filter. A
server with a custom task backend must provide
`:authorize_subscription_filter` and must not acknowledge an ID until it has
performed the equivalent access check.

`subscribe_resource/3` and `unsubscribe_resource/3` retain their legacy RPC
behavior before 2026-07-28. On a modern connection they maintain one
ref-counted desired URI set. Changes open and acknowledge an immutable
replacement stream before cancelling the old stream; only the committed
subscription ID delivers compatibility events:

```elixir
{:ok, _subscription} = Arbor.MCP.Client.subscribe_resource(client, uri)

receive do
  {:ex_mcp_resource_updated, ^uri, params} -> handle_update(params)
end

{:ok, _result} = Arbor.MCP.Client.unsubscribe_resource(client, uri)
```

`unsubscribe_resource/3` sends `resources/unsubscribe` (legacy) or drops the
URI from the ref-counted modern set. Implement
`c:Arbor.MCP.Server.Handler.handle_unsubscribe_resource/2` on a raw handler.

### List-changed notifications

Listen for catalog changes, then refetch. The server publishes with the
matching `Arbor.MCP.Server.notify_tools_changed/1`, `Arbor.MCP.Server.notify_resources_changed/1`, or `Arbor.MCP.Server.notify_prompts_changed/1` helper:

```elixir
{:ok, subscription} =
  Arbor.MCP.Client.listen(client, %{
    "resourcesListChanged" => true,
    "promptsListChanged" => true,
    "toolsListChanged" => true
  })

receive do
  {:ex_mcp_subscription, ^subscription, "notifications/resources/list_changed", _params} ->
    {:ok, resources} = Arbor.MCP.Client.list_resources(client)

  {:ex_mcp_subscription, ^subscription, "notifications/prompts/list_changed", _params} ->
    {:ok, prompts} = Arbor.MCP.Client.list_prompts(client)

  {:ex_mcp_subscription, ^subscription, "notifications/tools/list_changed", _params} ->
    {:ok, tools} = Arbor.MCP.Client.list_tools(client)
end

:ok = Arbor.MCP.Server.notify_resources_changed(server)
:ok = Arbor.MCP.Server.notify_prompts_changed(server)
:ok = Arbor.MCP.Server.notify_tools_changed(server)
```

After reconnect, subscriptions are opened with fresh JSON-RPC IDs. ArborMCP
refetches each affected list, resource, and task, then emits
`{:ex_mcp_subscription_resync, subscription, {:complete, snapshot}}` for a
generic subscription or `{:ex_mcp_resource_resync, subscription, snapshot}`
for the resource compatibility wrapper before releasing queued events.

Server listener defaults are 1,000 global registrations, 100 per principal,
500 per tenant, 100 queued events per listener, a 1 MiB encoded-message cap,
an 8 MiB aggregate queue cap, a one-hour maximum lifetime, 256 resource URIs,
256 task IDs, and a 64 KiB filter. Configure the registry child directly with
`:max_queue`, `:max_message_bytes`, and `:max_queue_bytes`, or pass the
corresponding server options (`:subscription_max_queue`,
`:subscription_max_message_bytes`, `:subscription_max_queue_bytes`,
`:subscription_max_lifetime_ms`, `:authorize_subscription_filter`, and
`:authorize_subscription_publication`). A message that exceeds its individual
cap, or a slow consumer that exhausts either queue bound, is closed fail-safe.
Publication authorization is checked again for every event; denial gracefully
closes the stream.

For clustered HTTP, start the application's PubSub process before each Runtime
that owns a subscription service. Configure that service's storage/fanout adapter
through its descriptor; a raw `:subscription_registry` selector is retired:

```elixir
children = [
  {Phoenix.PubSub, name: MyApp.PubSub},
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   services: [
     subscriptions: [
       options: [
         adapter:
           {Arbor.MCP.Server.Subscriptions.PubSub,
            pubsub_server: MyApp.PubSub,
            topic: "my_app:mcp:subscriptions:v1"}
       ]
     ]
   ]}
]
Supervisor.start_link(children, strategy: :one_for_one)
```

`Arbor.MCP.Server.Subscriptions.PubSub` has no hard Phoenix dependency. Its
`:pubsub_module` defaults to `Phoenix.PubSub` and may be replaced by any module
implementing `subscribe/2` and `broadcast_from/4`. Registrations and listener
processes stay node-local; untargeted publications fan out and each receiving
listener rechecks authorization. Publications carrying a `:transport_ref`
stay on the owning node. `publish/3` counts describe synchronous work in the
called registry, not eventual work on peers.

The bundled ETS storage makes global/principal/tenant limits per-node. If a
deployment requires cluster-wide quotas, supply a storage adapter backed by a
shared, atomic data store via the PubSub adapter's `:storage_adapter` option.
That adapter must still return only entries whose listener processes belong to
the current registry; use the shared store for reservation/accounting rather
than attempting to call remote listener PIDs as local registrations.

Over modern Streamable HTTP, each `subscriptions/listen` call is a dedicated
POST response stream. Cancelling `Arbor.MCP.Client.Subscription` closes that HTTP
response; it does not POST `notifications/cancelled`. An unexpected response
close opens a new listen request with a fresh JSON-RPC ID and runs the resync
flow described above. The server sends an SSE comment keepalive every 15
seconds by default so quiet disconnects are detected and intermediaries do not
expire an otherwise healthy stream:

```elixir
# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   protocol_mode: :modern_only}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
forward "/mcp", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  protocol_mode: :modern_only,
  subscription_keepalive_interval_ms: 15_000,
  subscription_max_lifetime_ms: :timer.hours(1)
```

Set `:subscription_keepalive_interval_ms` to a positive integer or
`:infinity`. Disabling keepalives delays detection of a quiet peer disconnect
until the next notification or server-initiated closure.

Other modern requests that use an SSE response stream also write comment
keepalives; `subscriptions/listen` uses only the subscription interval above,
and a legacy request's event stream gets none, since a legacy disconnect is
not a cancellation.
Set `:request_keepalive_interval_ms` to a positive integer (default `15_000`)
or `:infinity`, either on an `Arbor.MCP.HttpPlug` mount or in an owned
server's `http:` options. A failed write cancels the request handler and
releases its scheduler and writer capacity. Over TCP the first write after
the peer closes usually succeeds and only the next one fails, so on Bandit a
closed stream is usually noticed within two intervals. Cowboy terminates the
request process as soon as it sees the connection close, which cancels the
request without waiting for a write, for SSE and JSON responses alike. This
setting does not change JSON responses or the original request deadline. On
Bandit, a quiet disconnect on a JSON response is detected only when the server
writes or the request deadline expires.

### Request bodies

`:body_limit` (default `1_000_000` bytes) bounds a request body; a larger one
is answered `413`. `:body_read_timeout_ms` (default `15_000`, a positive
integer or `:infinity`) bounds how long a read waits for more of the body. The
wait also ends one second before the request deadline (a quarter of the time
left, when under four seconds are left), so that the read can still be
answered; `:infinity` leaves that as the only bound. Set either on an `Arbor.MCP.HttpPlug` mount or in an owned
server's `http:` options.

```elixir
plug Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  body_limit: 256_000,
  body_read_timeout_ms: 5_000
```

The wait is Bandit's to apply, and it is a wait for more of the body, not a
limit on the whole transfer:

- Over HTTP/1, Bandit waits that long for each 64 KiB of the body, so a body
  that keeps arriving at 64 KiB per timeout or faster is read in full. In a
  chunked body each chunk is a piece of its own, however small. Bandit does
  not check the request deadline (`request_timeout_ms`) between pieces or
  chunks, so a body that arrives slowly, most of all one in small chunks,
  can hold the connection past it, until the body ends or passes
  `:body_limit`, which is then answered `500` as an expired request, or
  until a piece takes longer than the wait, which Bandit answers `408`.
- Over HTTP/2, Bandit extends the wait as data arrives, as long as the data
  averages 1 KiB a second.

A body that stops arriving is then answered `408`: over HTTP/2 by the plug,
over HTTP/1 by Bandit itself, which also closes the connection. One bound
comes first when it is shorter: Bandit closes an HTTP/2 connection on which
no frame arrives for the listener's own `read_timeout` (60 seconds by
default, set with Bandit's `thousand_island_options: [read_timeout: ...]`),
without an answer. And a request with only a few milliseconds left
when the read starts can still expire first, and is then answered `500`.

Under Plug.Cowboy this option has no effect. The adapter reads until the body is
complete or over the limit, and Cowboy's `idle_timeout` (60 seconds by
default) closes a connection on which nothing arrives, without an answer; set
that option on the Cowboy listener to shorten it. Over HTTP/2 other streams on
the connection count as arrivals.

## Legacy notifications (MCP 2024-11-05 through 2025-11-25)

Legacy peers deliver `notifications/tools/list_changed`,
`notifications/prompts/list_changed`, `notifications/resources/list_changed`,
and `notifications/resources/updated` on the connection itself, with nothing
that correlates them to a request. `Arbor.MCP.Client.subscribe_notifications/3`
registers a local filter for those notifications and delivers each match to
the subscriber process. It accepts the same filter keys as `listen/3`, minus
`taskIds`:

```elixir
{:ok, listener} =
  Arbor.MCP.Client.subscribe_notifications(client, %{
    "toolsListChanged" => true,
    "resourceSubscriptions" => ["file:///project/config.json"]
  })

receive do
  {:ex_mcp_notification, ^listener, "notifications/tools/list_changed", _params} ->
    {:ok, tools} = Arbor.MCP.Client.list_tools(client)

  {:ex_mcp_notification, ^listener, "notifications/resources/updated", %{"uri" => uri}} ->
    {:ok, content} = Arbor.MCP.Client.read_resource(client, uri)
end

:ok = Arbor.MCP.Client.unsubscribe_notifications(listener)
```

This is a local listener, not a server-acknowledged subscription. The client
sends `resources/subscribe` once per listened URI, shared across listeners,
and `resources/unsubscribe` when the last listener naming a URI is removed;
list-change notifications need no request. The requested filter is
authoritative: a resource update for a URI the filter does not name is never
delivered. On a modern peer the call returns `{:error, :use_listen}`; use
`listen/3` there.

The client monitors the subscriber and removes the listener when it exits.
Listeners survive an automatic reconnect: after the client re-initializes it
re-sends `resources/subscribe` for every listened URI and sends
`{:ex_mcp_notification_reconnected, listener, %{resubscribed: uris, failed: [{uri, reason}]}}`.
When the client gives up reconnecting, disconnects, or stops, each subscriber
receives `{:ex_mcp_notification_closed, listener, reason}`. The full message
and lifecycle contract is in `Arbor.MCP.Client.NotificationListener`.

## Completions

`completion/complete` suggests values for a prompt argument or a resource
template argument. The client sends a `ref` map; the server callback receives
that same map as its first argument.

```elixir
# Prompt argument
{:ok, result} =
  Arbor.MCP.Client.complete(
    client,
    %{"type" => "ref/prompt", "name" => "code_review"},
    %{"name" => "language", "value" => "el"}
  )

# Resource template argument
{:ok, result} =
  Arbor.MCP.Client.complete(
    client,
    %{"type" => "ref/resource", "uri" => "file:///"},
    %{"name" => "path", "value" => "/src"}
  )

# Server
@impl true
def handle_complete(%{"type" => "ref/prompt", "name" => "code_review"}, argument, state) do
  prefix = Map.get(argument, "value", "")
  values = Enum.filter(["elixir", "erlang"], &String.starts_with?(&1, prefix))
  {:ok, %{completion: %{values: values, total: length(values), hasMore: false}}, state}
end

def handle_complete(%{"type" => "ref/resource", "uri" => "file:///"}, argument, state) do
  prefix = Map.get(argument, "value", "")
  values = Enum.filter(["/src", "/test"], &String.starts_with?(&1, prefix))
  {:ok, %{completion: %{values: values, hasMore: false}}, state}
end
```

Advertise `completions: %{}` from `handle_initialize/2` or
`server/discover` when the handler implements `handle_complete/3`.

Protocol ping, progress tokens, and request cancellation live in the
[Protocol Guide](PROTOCOL_GUIDE.md).

## Modern Streamable HTTP headers (MCP 2026-07-28)

After a connection settles on MCP 2026-07-28, the HTTP client is stateless:
it neither sends nor retains `Mcp-Session-Id` or `Last-Event-ID`. Every POST
mirrors the body protocol version and method into `MCP-Protocol-Version` and
`Mcp-Method`; `tools/call`, `resources/read`, and `prompts/get` also send
`Mcp-Name`. Unsafe UTF-8, leading/trailing whitespace, control characters,
and values shaped like the Base64 sentinel are encoded automatically.

Tool input properties may opt into routing headers:

```elixir
%{
  "type" => "object",
  "properties" => %{
    "region" => %{
      "type" => "string",
      "x-mcp-header" => "Region"
    }
  }
}
```

After `tools/list`, a modern HTTP `tools/call` mirrors a present non-null
argument as `Mcp-Param-Region`. String, integer, and boolean properties are
supported, including nested property paths. Invalid, duplicate, unreachable,
or unsupported annotations cause the server to omit that tool from a modern
list response. On a `-32020` header mismatch the client refreshes `tools/list`
and retries the tool call exactly once inside the original timeout.

The ArborMCP DSL returns its complete tool set and therefore needs no cursor
coordination. A raw handler that paginates a dynamic tool set must filter and
sort the full source collection before it slices the requested page:

```elixir
def handle_list_tools(cursor, state) do
  tools =
    state.dynamic_tools
    |> Arbor.MCP.Server.ResultNormalizer.prepare_tools_list()

  {page, next_cursor} = MyApp.Cursor.page(tools, cursor)
  {:ok, page, next_cursor, state}
end
```

Result normalization repeats this validation as a defensive boundary, but it
cannot correct a handler-owned cursor calculated from invalid definitions.

To check a `tools/call`, the server needs the called tool's definition, even
when the request has no `Mcp-Param-*` header, because a missing header is
rejected too. Tools added with `Arbor.MCP.Server.add_tool/3` carry their own.
For the others it calls the handler's `handle_get_tool/2` when the handler
defines it. Otherwise it calls `handle_list_tools/2` from the first page and
follows the cursors until the tool turns up, on every call and within the
request's deadline. A list that is dynamic or costly to build, as in a
gateway that asks upstream servers, should define the lookup:

```elixir
@impl true
def handle_get_tool(name, state) do
  # The definition as handle_list_tools/2 lists it, or nil if unknown here.
  {:ok, MyApp.Gateway.tool_definition(name), state}
end
```

The server trusts that definition and doesn't compare it with the list, so
it must be the one `tools/list` advertises for that name, with the same
`inputSchema` and every `x-mcp-header` annotation. A definition that leaves an
annotation out lets a request through without that header, or with a wrong
value, which the walk would reject. Only the handler can introduce that
mismatch, not a client, and returning `nil` is always safe. The DSL defines
`handle_get_tool/2` for its declared tools, from the same definitions its
`tools/list` pages through, and leaves it out for a module that overrides
`handle_list_tools/2`, so the check walks the list that module serves.

`nil` means the callback doesn't know the tool, and the server then walks the
list as before, so the check is never skipped. An `{:error, reason, state}`,
an invalid reply, or a definition with another `name` fails the request with
`-32020` "Tool schema unavailable", as a failed list page does; a raise or a
timeout ends the request as it would during the walk. During the walk,
`handle_list_tools/2` runs in the `tools/call` request's context, so
`Arbor.MCP.Server.Context.current().method` is `"tools/call"` there and
`"tools/list"` when a client lists. A list that leaves the tool out for
`"tools/call"` makes the server skip the check; define `handle_get_tool/2`
instead.

The server validates standard and annotated headers against the body before
tool dispatch. Custom raw `Mcp-Method`, `Mcp-Name`, `Mcp-Session-Id`,
`Last-Event-ID`, and `Mcp-Param-*` values supplied through the client's
`:headers` option are removed and replaced by protocol-derived values on
modern requests.

Treat all `Mcp-Param-*` values as sensitive routing data. ArborMCP does not attach
raw request headers to its Plug/client debug logs or telemetry. Configure
reverse proxies, load balancers, APM agents, and access-log middleware to
redact `Mcp-Param-*` just as they redact `Authorization` and cookies; those
systems observe headers before ArborMCP can sanitize their logs.

At a reverse proxy or load balancer, preserve individual request-header field
instances through the upstream hop or reject duplicates at the edge. Do not
collapse duplicate `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name`, or
`Mcp-Param-*` fields by selecting one value: once discarded, the application
cannot distinguish an ambiguous request from a valid one. It is safe for an
intermediary to apply a smaller header-size limit and reject early.

For response streams, use an HTTP/1.1-or-newer upstream connection, disable
request and response buffering, disable transformation/caching, preserve
`Content-Type: text/event-stream` and `X-Accel-Buffering: no`, and set the
proxy idle timeout above `:subscription_keepalive_interval_ms` and
`:request_keepalive_interval_ms`. The automated
proxy-boundary matrix sends literal HTTP bytes through two Cowboy connections
and a normalizing, buffering forwarding hop. Deployment CI should run the same
valid/duplicate/oversized/stream cases against the exact Nginx, HAProxy,
Envoy, ingress, or managed load-balancer configuration used in production.

### Modern result cache hints

MCP 2026-07-28 requires `ttlMs` and `cacheScope` on complete results from
`server/discover`, `tools/list`, `prompts/list`, `resources/list`,
`resources/templates/list`, and `resources/read`. ArborMCP supplies conservative
defaults when a handler omits them:

```elixir
%{
  ttlMs: 0,
  cacheScope: :private
}
```

`ttlMs: 0` means immediately stale; `private` prevents reuse across
authorization contexts. A `resources/read` handler may return the whole result
with `ttl_ms` / `cache_scope` (or the wire keys `ttlMs` / `cacheScope`) to
override those defaults, as in `{:ok, %{contents: contents, ttl_ms: 60_000},
state}`. `server/discover` has defaults of its own, one hour and `public`. For
the results the server builds itself, such as the lists and discovery, set
hints per method with the `:cache_hints` server option, as with the
TypeScript SDK's `cacheHints`; a handler's own fields take precedence. A
server whose discovery result differs by caller, its instructions for
example, sets `"server/discover" => [cache_scope: :private]`:

```elixir
Arbor.MCP.Server.start_link(
  handler: MyServer,
  transport: :stdio,
  cache_hints: %{
    "tools/list" => [ttl_ms: 300_000, cache_scope: :public],
    "resources/read" => [ttl_ms: 60_000]
  }
)
```

TTL must be a non-negative integer and scope must be `:public`, `:private`,
`"public"`, or `"private"`; `:cache_hints` is checked when the server starts.
Only use `public` when the result is safe to share across users, including on
authenticated endpoints. Each paginated response page carries its own hints,
and ArborMCP removes cache hints from `input_required` results.

Modern clients reject missing or invalid required hints. With the default
`:struct` response format they are available as `response.ttlMs` and
`response.cacheScope`; `format: :map` preserves the wire keys. The client keeps
each list page and resource read for its `ttlMs` (at most a day) and answers a
repeat request from it; change notifications drop what they make stale. See
"Response cache" in `Arbor.MCP.Client` for `:response_cache`,
`:default_cache_ttl_ms` and the per-call `:cache_mode`. A retried MRTR request,
which carries `inputResponses` or `requestState`, is never cached.

Pass request-local context into a handler with `:handler_opts`. The option can
be a static term, a one-arity function called with the `Plug.Conn`, a two-arity
function called with the `Plug.Conn` and decoded JSON-RPC request, or an MFA
tuple called as `apply(module, function, [conn, request | extra_args])`. Its
bounded result is available at `Arbor.MCP.Server.Context.current().application_context`;
it does not rerun handler initialization or replace the Runtime handler state.

```elixir
# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
forward "/mcp", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  handler_opts: fn conn ->
    [current_user: conn.assigns[:current_user]]
  end
```

## Resilience

Retries:

```elixir
  Arbor.MCP.Client.start_link(
    transport: :http,
    url: "https://api.example.com/mcp",
  retry_policy: [max_attempts: 3, initial_delay: 100, max_delay: 2_000]
)
```

Circuit breaker and health checks:

```elixir
Arbor.MCP.Client.start_link(
  transport: :http,
  url: "https://api.example.com/mcp",
  reliability: [
    circuit_breaker: [failure_threshold: 5, reset_timeout: 30_000],
    health_check: [check_interval: 60_000]
  ]
)
```

Over Streamable HTTP the client stays an HTTP client: each request after
establishment still POSTs from its own task, so calls run at the same time.
The circuit breaker admits every POST, from establishment on, and records how
it ended: a POST that crashes or that the client stops at a timeout is a
failure, and one whose caller cancels it or exits isn't counted. An open
circuit refuses a request with
`{:error, %Arbor.MCP.Error.TransportError{reason: :circuit_open}}` before
anything is sent. A request stream (a request with a progress token) is
admitted, but its outcome isn't recorded, and receives aren't counted. The
breaker's `:timeout` doesn't apply over HTTP: each exchange keeps its own
deadline, the caller's timeout or the transport's `:request_timeout`.

## Observability

An initial client connection failure returns its structured reason inside
`{:error, {:transport_connect_failed, reason}}`; callers can match a transport
or nested probe failure directly, without parsing an inspected string. Existing
dedicated handshake, initialization, and provider-failure envelopes remain.
**BREAKING:** consumers that matched inspected connection-error strings must
match terms when upgrading.

Each such failure emits `[:arbor_mcp, :client, :connect, :failed]`, with
measurements `%{count: 1}` and metadata `%{client: pid, reason: summary}`.
The summary is redacted and contains no raw response bodies or credentials.
The library's corresponding diagnostic is logged at debug level; the caller
can own its application error logging or attach a telemetry handler. A host
Supervisor may still report its own child-start failure using the public error.

### Operational telemetry and alerts

The MCP 2026-07-28 migration emits bounded operational events for era
selection, fallback and downgrade observations; unsupported-version retries;
MRTR rounds, failures and replay rejection; subscription reconnect and queue
pressure; and ambiguous HTTP reissue. See `Arbor.MCP.Telemetry` for the event list
and exact metadata shapes. Client response caching is implemented; cache hits
emit `[:arbor_mcp, :client, :cache, :hit]`. See `Arbor.MCP.Client`'s Response cache
documentation for TTL, invalidation, limits and bypass options.

Build deployment alerts from counts and rates, not raw payload dimensions:

- alert on any sustained `:downgrade_attempt`, and investigate even a single
  unexpected event for an endpoint previously pinned modern;
- alert immediately on MRTR `:request_state_key_unknown` or
  `:request_state_key_revoked`, and rate-alert on `:replay_rejected` or replay
  cache failures;
- watch the ratio of subscription queue `:closed` to `:coalesced`, plus
  reconnect attempts that repeatedly fail to reach `phase: :complete`;
- investigate spikes in unsupported-version retries, legacy fallbacks, or
  ambiguous HTTP reissues during a rollout.

Choose thresholds from normal traffic volume and rollout policy. Event
metadata never includes tool arguments, `_meta`, `inputResponses`, resource
contents or URIs, `Mcp-Param-*`, `requestState`, key IDs, credentials, raw
subscription IDs, filters, principals, or tenants. Preserve that boundary in
custom telemetry handlers and exporters.

## Logging

This section configures application/runtime logging. The MCP wire-level Logging
feature (`logging/setLevel`, per-request log levels, and
`notifications/message`) is deprecated as of MCP 2026-07-28 but remains
available throughout ArborMCP 1.x. New observability integrations should use
stderr for stdio diagnostics or OpenTelemetry for structured telemetry.

A client's `logging/setLevel` sets the minimum level for that client's own
connection: the server then sends it only `notifications/message` at that level
or above. It never changes the host's Logger configuration. Over legacy
Streamable HTTP, sessions don't yet apply the level.

On the client, `handle_progress/3` and `handle_log_message/3` receive progress
and log notifications on every transport.

For stdio servers, stdout must contain only JSON-RPC messages. ArborMCP 2.0
preserves the host's Logger levels, handlers, filters and application settings
during application startup and stdio connection. Configure every host log sink
before application startup so diagnostics cannot reach the protocol stream.
For a compiled release, put this in the host's configuration:

```elixir
# Host config/runtime.exs or config/config.exs
config :logger, :default_handler, config: [type: :standard_error]
```

This sends the default handler to stderr and preserves normal log levels.
Additional handlers must also use non-protocol sinks. A dependency's own config
is not loaded by its consumers. The old `config :arbor_mcp, stdio_mode: true`
flag no longer suppresses logging automatically.

The exported <code>Arbor.MCP.Internal.StdioLoggerConfig.configure/0</code> remains an
explicit legacy host opt-in: it sets the library flag and VM-global Logger,
`:logger` application and OTP primary levels to `:emergency`. It does not route
logs to stderr and suppresses unrelated application logs. No library startup or
transport connection calls it in 2.0.

Standalone commands and examples route their own default handler to stderr
before starting applications. For an already running VM, OTP's `:logger_std_h`
requires replacing the host-owned handler to change its `:type`; updating that
field in place is unsupported. Preserve the handler's level, formatter, filters
and other configuration when replacing it. `Mix.install/2` can still print
compiler/dependency output before the protocol starts even with `verbose: false`;
use compiled releases for clean stdout from process boot.

Send ad hoc diagnostics to stderr:

```elixir
IO.puts(:stderr, "debug")
```

Security-boundary logs describe payload types and sizes and use short hashes
for opaque session, progress, and origin identifiers. OAuth failures and HTTP
handler results are not rendered verbatim. Preserve that rule in custom
handlers: record a correlation ID and safe error class locally, and return a
stable generic error across the wire.

For HTTP and BEAM-local development:

```elixir
Logger.configure(level: :debug)
```

## Security

HTTP clients can use headers:

```elixir
Arbor.MCP.Client.start_link(
  transport: :http,
  url: "https://api.example.com/mcp",
  headers: [{"Authorization", "Bearer #{token}"}]
)
```

For server-side HTTP concerns, compose Plug/Phoenix pipelines before
`Arbor.MCP.HttpPlug`.
