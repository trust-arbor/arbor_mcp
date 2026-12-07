# ArborMCP Transport Guide

ArborMCP supports stdio, Streamable HTTP, BEAM-local, and test transports. The
deprecated MCP 2024-11-05 HTTP+SSE transport is an explicit compatibility
option, not a new-server default.

## Overview

| Transport | Identifier | Best For |
|-----------|------------|----------|
| stdio | `:stdio` | Official MCP subprocess transport |
| Streamable HTTP | `:http` | Remote servers and Phoenix apps |
| Legacy HTTP+SSE | `:sse` | Deprecated 2024-11-05 `GET /sse` + `POST /message` |
| BEAM-local | `:beam` | Local Elixir client/server pairs |
| Test | `:test` | In-memory tests |

## stdio

The stdio transport spawns an external MCP server process and exchanges
newline-delimited JSON-RPC.

```elixir
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :stdio,
    command: ["node", "server.js"],
    cd: "/path/to/project",
    env: [{"NODE_ENV", "production"}]
  )
```

Supported options:

- `:command` - executable plus arguments as a list.
- `:cd` - subprocess working directory.
- `:env` - environment variables as `{"KEY", "VALUE"}` tuples.
- `:timeout` - client operation timeout.

Stdio servers must write only JSON-RPC to stdout. ArborMCP 2.0 preserves
VM-global Logger and Application settings. The host configures diagnostics to
stderr or another non-protocol sink before application startup. See
[Configuration — Logging](CONFIGURATION.md#logging) for release configuration
and the retained explicit legacy suppression utility.

Stdio frames are UTF-8 bytes. The process locale decides whether the VM
opens stdio as a character device (UTF-8 locales) or a byte device (any
other locale, or none), and the stdio transports read and write it the
matching way: characters on a character device, bytes on a byte device.
Both are byte-exact for UTF-8, so a server launched with no locale
(launchd, systemd, a host that passes a minimal environment) and a server
launched from a UTF-8 shell behave identically. The transports do not change
the device's mode; OTP 27 cannot switch a unicode-mode stdin after startup,
and the device is shared with the rest of the VM. They do consult it on
every read and write, because OTP switches a unicode-mode stdio to latin1
for good when it meets input it cannot decode, and one bad line from a peer
must not corrupt every frame after it. A byte-order mark at the start of the
stream is stripped from the first frame.

One limitation remains on OTP 27 under a UTF-8 locale: if a peer sends
bytes that are not valid UTF-8, the OTP 27 io server leaves its input buffer
half decoded and reports a mode that matches neither half, and the session
ends at that point. OTP 28 and newer drop the bad line and continue. Peers
that speak MCP send UTF-8, so this only matters with a hostile or broken
peer; deployments on OTP 27 that must survive it should run under a C
locale, where stdio is a byte device from the start.

The VM's filename encoding is a separate setting and is locale-driven on
Linux (always UTF-8 on macOS). A Linux release whose resource handlers list
or open files with non-ASCII names should set `+fnu` in `vm.args`; that is
an application concern, not a transport one.

## Streamable HTTP

HTTP clients and the mounted `Arbor.MCP.HttpPlug` remain core. A standalone
server needs the qualified backend dependencies listed in the
[HTTP listener guide](HTTP_LISTENERS.md) and uses
`http_adapter: :cowboy` (the default) or `:bandit`. See the
[HTTP listener guide](HTTP_LISTENERS.md) for version floors and lifecycle.

The HTTP transport supports two wire shapes on one MCP POST endpoint. A
protocol mode determines how the client establishes the era; it is not a
choice between separate `:http` transport modules.

| Behavior | Legacy Streamable HTTP (2025-03-26–2025-11-25) | Modern Streamable HTTP (2026-07-28) |
|---|---|---|
| Establishment | `initialize`; server may mint `Mcp-Session-Id` | `server/discover`; no protocol session |
| Client messages | POST; session header after initialization | A fresh stateless POST for every message |
| Ordinary response | JSON or request-owned SSE | JSON or request-owned SSE |
| Independent notifications | Optional standalone GET SSE stream | `subscriptions/listen` POST response stream |
| Server needs client input | JSON-RPC request on an SSE stream | `input_required` result followed by a new client POST |
| Resume/termination | `Last-Event-ID`; DELETE session | Not resumable; close the owning response stream |

The client's `use_sse` option controls the standalone GET stream used by
legacy Streamable HTTP. ArborMCP disables it, clears any session ID, and stops
sending `Last-Event-ID` after a connection settles modern. Modern request and
subscription streams use SSE on the owning POST response automatically and do
not require `use_sse: true`.

In the legacy era an ArborMCP server answers a request that carries
`_meta.progressToken` with request-owned SSE when the client's `Accept` header
names `text/event-stream` with a quality above zero (not `q=0`, and not just
`*/*`), as the TypeScript SDK's servers do: the request's
progress, and its callback's other notifications, arrive ahead of the result.
Other legacy requests get JSON. Their callback's progress, log messages and
list changes, and every request a callback sends to the client (roots,
sampling, elicitation), go to that session's GET stream and never to another
session's; with no GET stream open they return `{:error, :stream_closed}`.
As those revisions ask, a legacy request whose connection goes away isn't
taken for cancelled: it runs to its end, under its original deadline, and its
response, which nothing can carry any more, is released. A modern request is
cancelled with its connection. The server closes a GET stream at the Runtime's `:request_timeout_ms`; the
client keeps its session and opens the stream again with `Last-Event-ID`. A
server that answers that GET with 405 no longer offers the stream, and the
client carries on POST-only.

A legacy server answers 404 to a request that carries a session it has ended,
after a restart for example, and the client must then start a new session
(Session Management, 2025-03-26 and later). The request that got the 404 fails
with `%Arbor.MCP.Error.TransportError{reason: {:session_expired, detail}}`,
where `detail` is `{:http_error, 404, body}` for a POST and
`{:sse_error, {:http_error, 404}}` for the reopened GET stream. The client does
not send it again, since a tool call may not be safe to repeat, and
`Arbor.MCP.Client.delivery_outcome/1` reports `:unknown` for it, as for any
error the server answered. Requests still in flight on the session fail with
the same error. The client then closes the transport as for a lost
connection: it sends the session DELETE and stops its `reliability:`
components. It reconnects under `:reconnect_backoff`, with an `initialize`
that carries no session id, so the server starts a new session; a configured
`:session_id` is not used again. Requests made before the new session is
ready get `{:error, :not_connected}`. With `reconnect: false` the client goes
`:disconnected` instead. A 404 for a request without a session id, and every
modern 404, stays `{:http_error, 404, body}`, since a 2026-07-28 connection
has no session.

A list change sent outside a callback, such as
`Arbor.MCP.Server.notify_tools_changed(runtime)` or the `add_tool/3` family,
isn't addressed to a session. It goes to every modern `subscriptions/listen`
stream whose filter matches and to every legacy session whose GET stream is
open at that moment. It carries no data, only a prompt to fetch the list
again, and each session's fetch is authorized on its own. A legacy session
with no open GET stream, including one whose client is about to reopen it,
misses the change rather than having it queued; its client can list again
after reopening. Each session takes the change into its own bounded replay,
which its stream writes out, so a slow or dead stream holds up neither the
others nor the caller. The call returns `:ok` when every matching
subscription and every open session took the change, and
`{:error, :partially_delivered}` when some didn't.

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
    dns_timeout_ms: 1_000,
    max_request_bytes: 8_388_608,
    max_response_bytes: 8_388_608,
    max_stream_buffer_bytes: 1_048_576
  )
```

Supported client options include:

- `:url` - base URL or full MCP endpoint URL.
- `:endpoint` - endpoint path when it is not included in `url`.
- `:headers` - additional request headers.
- `:protocol_mode` - `:legacy_only`, `:prefer_legacy`, `:prefer_modern`, or
  `:modern_only`; see the [Configuration Guide](CONFIGURATION.md#protocol-eras-and-modes).
- `:use_sse` - enable the legacy Streamable HTTP GET stream, defaults to `true`.
- `:session_id` - resume an existing legacy Streamable HTTP session: the
  client's `initialize` carries it. If the server answers that `initialize`
  with 404 because it has ended the session, the client sends one more
  `initialize`, without the id, and starts a new session. That `initialize`
  gets its own `:handshake_timeout`, within what the connection's
  `:establish_timeout` has left. If that one fails too, `start_link/1` or the
  reconnect reports its failure. A connection attempt offers the ended
  session once, even when it goes on to initialize again (a `:prefer_legacy`
  retry with another revision), and once the server has ended the configured
  session, no later reconnect offers it again.
- `:protocol_version` - requested legacy revision, or a modern probe revision
  when the selected mode enables it.
- `:timeout` - connect timeout.
- `:request_timeout` - single request timeout for sends that carry no caller
  deadline. A request's own `:timeout` decides how long the client waits for
  its response.
- `:stream_handshake_timeout` - wait for SSE stream startup.
- `:stream_idle_timeout` - allowed SSE idle time.
- `:dns_timeout_ms` - DNS-resolution deadline, defaults to one second.
- `:dns_resolver` - injectable resolver used primarily for controlled testing.
- `:allowed_private_hosts` - exact hostnames intentionally permitted to resolve
  to RFC 1918 or IPv6 ULA addresses. Wildcards are rejected; loopback hostnames
  and literals are supported without an exception for local MCP servers.
- `:max_retry_delay` - cap for SSE reconnect delay.
- `:max_request_bytes` - maximum encoded HTTP request body.
- `:max_response_bytes` - maximum JSON or complete streamed response body.
- `:max_stream_buffer_bytes` - maximum incomplete SSE data retained while
  waiting for a frame delimiter.
- `:security` - client-side security validation configuration.
- `:auth` / `:auth_provider` - OAuth/auth provider integration.

HTTP requests use finite absolute deadlines, identity encoding, redirect-free
clients, and incremental response limits. A delimiter-free SSE slow drip cannot
extend the idle deadline indefinitely; the peer must complete a frame within
the configured timeout and buffer limit. Before every connection ArborMCP validates
the complete DNS answer and pins the socket to an approved address while keeping
the original hostname for HTTP Host, TLS SNI, and certificate validation. Mixed
public/private answers, link-local addresses, and reserved ranges fail closed.

For OAuth client registration, choose one `auth` value below and pass it as
`auth: auth` when starting the HTTP client:

```elixir
auth = %{
  client_registration:
    {:pre_registered, "client-id", {:env, "MCP_CLIENT_SECRET"}},
  credential_issuer: "https://auth.example.com",
  redirect_port: 8080
}

# Or a self-hosted Client ID Metadata Document:
auth = %{
  client_registration:
    {:cimd, "https://client.example/oauth/metadata.json"}
}
```

`:auto` uses pre-existing compatibility keys first, then a configured
`client_metadata_url` when the authorization server advertises CIMD, then
deprecated DCR only when `registration_endpoint` is advertised. DCR requires
an explicit `application_type: :native | :web` and a stable `redirect_port`;
ArborMCP never invents a CIMD URL or guesses the application type. A missing
strategy returns an actionable registration error.

Pre-registered credentials must include `credential_issuer` on every protocol
version, including the default legacy revision (`2025-11-25`), the
`client_id` / `client_secret` compatibility aliases, and
`DiscoveryFlow.execute/1`. It is compared exactly with discovered AS
metadata; trailing slashes are not normalized. A missing or mismatched
binding fails closed and the secret is never sent to another origin. To retain DCR credentials and
tokens safely across flows, configure an adapter implementing
`Arbor.MCP.Authorization.CredentialStore`; registrations are issuer + client-ID
bound and tokens use the complete authorization partition. See the
[Configuration Guide](CONFIGURATION.md#issuer-bound-credential-persistence).

### Modern POST shape

Every modern request is a new POST whose body contains one JSON-RPC request.
The client advertises both response types:

```http
POST /mcp HTTP/1.1
Accept: application/json, text/event-stream
Content-Type: application/json
MCP-Protocol-Version: 2026-07-28
Mcp-Method: tools/call
Mcp-Name: weather

{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{...}}
```

ArborMCP derives the routing headers from the validated body. It strips custom
values for reserved MCP headers before sending a modern request, so callers
cannot create a header/body disagreement.

| Header | When sent | Meaning |
|---|---|---|
| `MCP-Protocol-Version` | Every modern request | Mirrors modern `_meta.protocolVersion` |
| `Mcp-Method` | Every modern request | Mirrors the JSON-RPC method |
| `Mcp-Name` | `tools/call`, `resources/read`, and `prompts/get` | Mirrors the addressed tool, resource, or prompt |
| `Mcp-Param-*` | Annotated `tools/call` inputs | Mirrors schema-selected routing parameters |

Header names are case-insensitive on the wire. `Mcp-Param-*` values may
contain sensitive routing data; redact them in reverse-proxy, load-balancer,
and APM logs as well as application logs.

The server returns one of these shapes:

- `application/json` with the final JSON-RPC response;
- `text/event-stream` with request-related notifications and then the final
  response; or
- `202 Accepted` with no body for an accepted notification POST.

A method the server doesn't implement, or one behind a capability it doesn't
advertise, is answered with `404 Not Found` and a JSON-RPC `-32601` error,
also for a request whose progress token would have opened an event stream,
as long as nothing has been written to that stream yet. The client returns
that error as it would one from a `200`, and keeps its connection. A `404`
without a JSON-RPC error for the request stays an HTTP error.
A server that advertises a capability but leaves out part of it, such as
resource templates beside resources, or completion for one prompt argument,
answers that part with an empty list or completion rather than `-32601`.

A modern result always has `resultType: "complete"` or
`resultType: "input_required"`. For `input_required`, the client satisfies the
embedded elicitation, sampling, or roots requests and sends the original
operation again as a new POST with `inputResponses` and the opaque
`requestState`. ArborMCP never turns those inputs into independent server-to-client
JSON-RPC requests on the HTTP stream.

Long-lived notifications use a `subscriptions/listen` request. Its POST
response stays open as SSE, begins with the subscription acknowledgement, and
then carries only the notification categories selected by that request.
Closing a modern request/subscription response stream is the cancellation
signal; there is no session DELETE and no resumable `Last-Event-ID` cursor.
For a modern SSE request response other than `subscriptions/listen`, which
has its own keepalive, the server writes comment keepalives every
`:request_keepalive_interval_ms` (15 seconds by default). A failed write,
of a keepalive or of a progress or log notification, cancels the running
handler and releases its Runtime capacity. The client has closed the stream,
which is how it cancels, so that write, like a failed write of the final
response, ends the response without logging an error. Over TCP the
first write after the client closes usually succeeds and the next one fails,
so on Bandit the close is usually noticed within two intervals. Cowboy instead
terminates the request process when it sees the connection close, which
cancels the request without waiting for a write. JSON responses do not use
keepalives, so on Bandit a quiet disconnect there is detected at the next
write or the request deadline. A legacy request's event stream gets no
request keepalives, since a legacy disconnect is not a cancellation. Set the
interval to `:infinity` to disable request stream keepalives.

A `:modern_only` HTTP mount returns `405 Method Not Allowed` for GET or DELETE
on the MCP endpoint, ignores legacy session headers, and never exposes the
deprecated HTTP+SSE endpoints. A dual-era mount must retain whatever legacy
GET/DELETE behavior its enabled legacy clients need, so use request metadata
and the settled client era—not the mere presence of HTTP—to reason about the
wire shape.

### Safe era fallback

With `:prefer_modern`, ArborMCP sends a bounded `server/discover` probe first. It
falls back to `initialize` only when the response is recognized as evidence of
a legacy peer and the transport is still usable. Over HTTP, a probe that gets
no answer within `:era_probe_timeout` is such evidence too, as MCP 2026-07-28
says: each POST stands alone, so a late answer to the probe cannot reach the
`initialize` that follows. A recognized modern error, unsupported modern
revision, authentication failure, or broken transport is surfaced instead of
being silently downgraded. `:modern_only` never falls back.

Over stdio the probe is the first message a newly spawned server reads, so
the client waits for the server to start as well as to answer. Unless
`:era_probe_timeout` is set, that wait is bounded by `:handshake_timeout`
(10 s by default), the time a legacy `initialize` gets, so a server that is
slow to start connects in every mode. The establishment bound covers both:
`:handshake_timeout` plus the probe's bound, 20 s by default.

A stdio server that exits without answering the probe (Python `mcp` 1.8
and earlier do) or answers nothing within its bound gives no evidence on
that pipe, and a late answer could still reach anything sent after the
probe. Under `:prefer_modern` the client closes that process (EOF, then TERM
and KILL) and, once the close is confirmed, starts a fresh one with the same
options and initializes it: once per connection attempt, reconnects
included, within `:establish_timeout`. A process that cannot be confirmed
stopped is not replaced, by a retry or a reconnect either; `start_link/1`
returns
`{:error, {:transport_connect_failed, {:probed_server_stop_unconfirmed, ...}}}`.
A modern-only server fails on the new `initialize` with the versions it
supports. Those are the only two triggers: a live server's error answer,
such as `-32601`, leads to `initialize` on the same pipe, and malformed
output (a JSON-looking line that is not valid JSON-RPC, a message other
than a notification that is not the answer, or a frame cut off or over
`:max_frame_bytes`) fails the connection. Valid notifications, which the
probe skips, and non-JSON lines such as banners and logs, which stdio
ignores everywhere, are no answer. `:modern_only` fails with the probe error and never
respawns.

Successful modern observations are pinned by endpoint and relevant transport
configuration. Legacy observations expire (five minutes by default) so an
upgraded endpoint is eventually probed again. Pass `reset_era_cache: true` for
an intentional re-probe after an operator-controlled deployment change.

An UnsupportedProtocolVersionError (`-32022`) answer to the probe whose
`supported` list names only legacy revisions is evidence of a legacy peer:
MCP says to continue with a listed version, and for a legacy one that means
`initialize`, offering the client's preferred listed revision. A server
rolled back to `protocol_mode: :legacy_only` answers the probe that way on
every transport. A list that also names a modern or unknown revision is not
such evidence.

### Phoenix/Plug Server

```elixir
# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   protocol_mode: :prefer_modern}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
scope "/mcp" do
  pipe_through [:api, :mcp_auth]

  forward "/", Arbor.MCP.HttpPlug,
    runtime: MyApp.MCPRuntime,
    protocol_mode: :prefer_modern,
    cors_enabled: true
end
```

Put HTTP concerns in Plug pipelines before `Arbor.MCP.HttpPlug`: authentication,
request signing, rate limiting, CORS/origin decisions, and DNS rebinding checks.

### Deprecated MCP 2024-11-05 HTTP+SSE

The pinned MCP 2024-11-05 two-endpoint transport remains available in
ArborMCP 2.x by explicitly opting in:

```elixir
# In Application.start/2, before the borrowed Phoenix endpoint:
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   protocol_mode: :legacy_only}
]
Supervisor.start_link(children, strategy: :one_for_one)

# In the router:
forward "/mcp", Arbor.MCP.HttpPlug,
  runtime: MyApp.MCPRuntime,
  protocol_mode: :legacy_only,
  legacy_http_sse: true
```

The GET endpoint defaults to `/sse`; its first event is `endpoint`, containing
the POST URI (default `/message`) and session ID. Configure those paths with
`:legacy_http_sse_path` and `:legacy_http_sse_post_path`. ArborMCP 2.x rejects
the former server constructor aliases `:sse_enabled` and `:use_sse`; use
`:legacy_http_sse` for this transport. The HTTP client option `:use_sse` remains
available for legacy Streamable HTTP GET streams. New servers should use
Streamable HTTP and leave `:legacy_http_sse` off. Selecting
`:prefer_legacy` or `:prefer_modern` does not enable this transport;
`:modern_only` disables it even if the compatibility flag is present.

### Client: GET `/sse` + POST `/message`

A 2024-11-05 client opens **GET `/sse` first**. The first event is
`endpoint`; its data is the POST URI (default `/message`) plus `sessionId`.
JSON-RPC then goes to that POST path. Responses and server requests arrive
on the GET stream.

```elixir
# Server — two-endpoint transport (not Streamable HTTP)
children = [
  {Arbor.MCP.Server.Runtime,
   name: MyApp.MCPRuntime,
   handler: MyApp.MCPServer,
   handler_args: [],
   transport: :mounted_http,
   protocol_mode: :legacy_only}
]
{:ok, _runtime_supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

# This host owns the Cowboy listener; the mounted Runtime borrows it.
{:ok, _listener} =
  Plug.Cowboy.http(
    Arbor.MCP.HttpPlug,
    [
      runtime: MyApp.MCPRuntime,
      protocol_mode: :legacy_only,
      legacy_http_sse: true,
      legacy_http_sse_path: "/sse",
      legacy_http_sse_post_path: "/message"
    ],
    port: 4000
  )

# Client — GET /sse first, then POST to the advertised /message URI
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :sse,
    url: "http://localhost:4000"
  )

# If the plug is forwarded under a prefix, include that prefix in url.
# Custom GET/POST paths match :legacy_http_sse_path / :legacy_http_sse_post_path.
# sse_path is joined to url, prefix included; post_path is a path on the
# origin of url, so it names the prefix itself.
{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :sse,
    url: "http://localhost:4000/mcp",
    sse_path: "/events",
    post_path: "/mcp/inbox"
  )
```

Open GET `/sse` with `Accept: text/event-stream` first. The first event is
`endpoint`; JSON-RPC then goes to the advertised POST URI (default
`/message?sessionId=...`). This is **not** Streamable HTTP. The client accepts
an advertised URI only on the origin of `url:` (same scheme, host and port) and
otherwise fails with `:endpoint_origin_mismatch`; with `post_path:` it POSTs to
that path on the origin of `url:` instead, keeping the advertised query.

Over HTTPS, the client takes the same TLS settings as `transport: :http`
under `security: %{tls: ...}`, for example `security: %{tls: %{cacerts: certs}}`
to trust a private CA. Other `:security` keys do not apply to this transport.
`Arbor.MCP.Client.start_link(transport: :http, use_sse: true)` GETs the same MCP
endpoint after `initialize`; `use_sse: false` disables that standalone GET.
`transport: :sse` is the 2024-11-05 two-endpoint client.

## BEAM-Local

The BEAM-local transport carries MCP-shaped maps/lists as Elixir terms between
local processes. It does not JSON encode/decode in the transport, but it still
uses the MCP lifecycle, request IDs, capabilities, and handler callbacks. Its
protocol mode selects legacy `initialize` or modern `server/discover` plus
per-request context, exactly as stdio does.

```elixir
{:ok, server} =
  MyServer.start_link(
    transport: :beam,
    protocol_mode: :prefer_modern
  )

{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :beam,
    server: server,
    protocol_mode: :prefer_modern
  )
```

Supported options:

- server side: `transport: :beam` on a DSL/handler server, with optional
  `protocol_mode`.
- client side: `transport: :beam`, `server: pid`, optional `protocol_mode` and
  `timeout`.

**Tip:** For a fast local verification of these BEAM + DSL + Client patterns (no re-installs), run `mix examples.getting_started` from the project root after `mix compile`.

BEAM-local does not provide service discovery or distributed registry behavior.
If you need a pool or registry of server processes, keep that in your
application supervision layer and pass the selected server PID to the client.

## Test Transport

Use `:test` for in-memory tests where both endpoints are in the same process
tree:

```elixir
{:ok, server} =
  Arbor.MCP.Server.HandlerServer.start_link(
    transport: :test,
    handler: MyServer
  )

{:ok, client} =
  Arbor.MCP.Client.start_link(
    transport: :test,
    server: server
  )
```

## Reliability

Client retries:

```elixir
Arbor.MCP.Client.start_link(
  transport: :http,
  url: "https://api.example.com/mcp",
  retry_policy: [max_attempts: 3, initial_delay: 100, max_delay: 2_000]
)
```

Transport wrapper:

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
anything is sent. A request the client refuses before sending it, because
its auth provider gave no token for it or gave one the server had already
rejected, never reached the server, so the breaker doesn't count it. A
request stream (a request with a progress token) is admitted, but its
outcome isn't recorded, and receives aren't counted. The breaker's
`:timeout` doesn't apply over HTTP: each exchange keeps its own deadline,
the caller's timeout or the transport's `:request_timeout`.

## Telemetry

Transports emit connection and message telemetry. BEAM-local events use the
generic transport event names with `metadata.transport == :beam`:

- `[:arbor_mcp, :transport, :connection, :opened]`
- `[:arbor_mcp, :transport, :message, :sent]`
- `[:arbor_mcp, :transport, :message, :received]`

## Selection Guide

- Use `:stdio` for official subprocess MCP servers.
- Use `:http` for network boundaries and Phoenix integrations.
- Use `:beam` for trusted local Elixir processes.
- Use `:test` for tests.
