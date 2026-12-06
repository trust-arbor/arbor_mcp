defmodule Arbor.MCP.HttpPlug do
  @moduledoc """
  HTTP Plug for MCP (Model Context Protocol) requests.
  Compatible with Phoenix and Cowboy servers.

  This plug provides Streamable HTTP transport for MCP servers, allowing
  integration with standard Elixir web applications. Modern SSE responses are
  owned by the POST request that opened them and require no transport flag.

  The deprecated MCP 2024-11-05 HTTP+SSE transport remains available with
  `legacy_http_sse: true`. The server options `:sse_enabled` and `:use_sse`
  are retired. New servers do not enable this deprecated transport by default.
  Every mount requires an explicit supervised Runtime; handler-only mounts and
  raw session, replay or subscription-manager overrides raise before effects.

  ## Runtime mounts and request context

  Start one `Arbor.MCP.Server.Runtime` under the application's supervision tree
  and mount this plug with `runtime: MyApp.MCPRuntime`. The runtime initializes
  its handler once from `Runtime.handler_args`; every POST uses that same
  scheduler and handler state.

  Use `transport: :mounted_http` for a host-managed listener. The host resolves
  compatible backend dependencies within the package security floors; the
  exact standalone constructor checks for `transport: :http` do not apply to
  this mount. See the [HTTP listener guide](HTTP_LISTENERS.md).

  On a runtime mount, `:handler_opts` supplies per-request application context,
  available as `Arbor.MCP.Server.Context.current().application_context`. It may
  be a static term, a one-arity function called with the `Plug.Conn`, a two-arity
  function called with the connection and decoded JSON-RPC request, or an
  `{module, function, extra_args}` tuple called with `[conn, request | extra_args]`.
  The context is charged before dispatch. Resolution and validation cannot
  extend the original HTTP entry deadline. Configure the runtime's
  `:request_timeout_ms` for work lifetime.

  ## Usage

      # In the host application's supervision tree
      {Arbor.MCP.Server.Runtime,
       name: MyApp.MCPRuntime, transport: :mounted_http,
       handler: MyApp.MCPServer, handler_args: []}

      # Borrow the host listener and mount the existing runtime
      {:ok, _} = Plug.Cowboy.http(Arbor.MCP.HttpPlug,
        [runtime: MyApp.MCPRuntime, path: "/mcp"], port: 4000)

      # With Phoenix (router)
      scope "/api" do
        forward "/mcp", Arbor.MCP.HttpPlug,
          runtime: MyApp.MCPRuntime, path: "/mcp"
      end

  The plug answers every request it receives and halts the connection
  afterwards, so mount it with `forward` (or behind your own path match when
  placing it directly in an endpoint) rather than as an unconditional endpoint
  plug. Routing is relative to the mount point: the MCP endpoint is the mount
  root, and the RFC 9728 `/.well-known/oauth-protected-resource` metadata is
  served under the mount. A router forward at `/api/mcp` therefore never sees
  the host-root form that clients fetch
  (`/.well-known/oauth-protected-resource/api/mcp`); mount
  `Arbor.MCP.Plugs.ProtectedResourceMetadata` at the host root to serve it.

  ## OAuth 2.1 Integration

  To enable OAuth 2.1 bearer token validation:

      plug Arbor.MCP.HttpPlug,
        runtime: MyApp.MCPRuntime,
        oauth_enabled: true,
        resource: "https://mcp.example.com/mcp",
        authorization_servers: ["https://auth.example.com"],
        auth_config: %{
          introspection_endpoint: "https://auth.example.com/introspect",
          realm: "my-mcp-server" # Optional, defaults to server_info.name
        }

  ### Principals (`:principal_id`, `:tenant_id`, `:client_principals`)

  Each request runs as a principal. The principal decides who may cancel a
  modern request from a separate POST, resume its MRTR `requestState`, use a
  legacy session or read a stored task, and how subscriptions are authorized
  and limited. Set `:principal_id` (and `:tenant_id`) to a string, or to a
  function or `{module, function, extra_args}` resolver called with
  `conn, request, token_claims`. What the host sets always wins. To run
  requests without a principal on purpose, use a resolver that returns `nil`.
  A literal `principal_id: nil` is the same as leaving the option out, so a
  config value that is unexpectedly `nil` can't drop the token's binding.
  Otherwise a validated token's principal is its `sub` claim (or the
  `principal_id` claim a token verifier returns), unchanged.

  A token without `sub` is refused with `401 invalid_token`. An introspection
  response (RFC 7662) may leave `sub` out, and then nothing tells one user's
  token from another user's of the same OAuth client, or from a
  client-credentials token, so the client can't stand in for a user. If your
  authorization server leaves `sub` out only of client-credentials tokens, set
  `client_principals: true`: such a token then runs as `"client:" <> client_id`.
  The option reserves the `client:` prefix for these principals, so a token
  whose `sub` (or `principal_id` claim) starts with `client:` is refused too,
  and no user can share a client's principal. Every other subject keeps its
  value, so turning the option on doesn't move existing users. A token with a
  `username` but no `sub` is still refused. If your authorization server leaves
  `sub` out of user tokens too, resolve `:principal_id` from a claim that
  identifies the user.

  A mount accepts tokens from one issuer (`:expected_issuer`), so `sub` isn't
  prefixed with it. Mounts with different issuers that share a Runtime and an
  endpoint path, or an MRTR key ring, should resolve distinct principals or
  tenants.

  ## Security

  ### Origin validation (`:validate_origin`, `:allowed_origins`)

  With `validate_origin: true` (the default), any request carrying an
  `Origin` header is rejected with `403` unless the origin is listed in
  `:allowed_origins` (or `:allowed_origins` is `:any`). There is no
  "same origin as the Host header" fallback: in a DNS rebinding attack the
  Host header is attacker-controlled, so such a comparison would always pass.

  Requests **without** an `Origin` header are allowed. Non-browser clients
  (CLIs, SDKs, server-to-server callers) do not send the header; use
  `:allowed_hosts` to protect them against DNS rebinding.

  ### Host validation (`:allowed_hosts`)

  `:allowed_hosts` is either `:any` (default, no restriction) or a list of
  hostnames. When a list is given, requests whose `Host` header does not
  match an entry are rejected with `421` before any processing. Ports are
  ignored and IPv6 hosts match with or without brackets, so
  `allowed_hosts: ["localhost", "127.0.0.1", "[::1]", "::1"]` accepts
  `localhost:4000` and `[::1]:8080`. Servers started via
  `Arbor.MCP.Server.Transport` with a localhost bind get this allow-list by
  default.

  ### Request bodies (`:body_limit`, `:body_read_timeout_ms`)

  A request body may hold up to `:body_limit` bytes (default: `1_000_000`); a
  larger one is answered `413`. While the body is being read, the plug waits
  up to `:body_read_timeout_ms` milliseconds (default: `15_000`) for more of
  it, and never to the request's own deadline: the wait ends a second before
  it, or a quarter of the time left before it when under four seconds are
  left. `:infinity` leaves that as the only bound.

  The wait is Bandit's to apply. Over HTTP/1 it is the wait for each 64 KiB
  of the body, and for each chunk of a chunked one. Over HTTP/2 it grows with the data that arrives, as long as
  that averages 1 KiB a second. A body that stops arriving is answered `408`,
  and an HTTP/1.x connection is then closed. Under Plug.Cowboy this option
  has no effect: it reads until the body is complete or over the limit, and
  Cowboy's own `idle_timeout` (60 seconds by default) closes a connection on
  which nothing arrives, without an answer.

  ### Deprecated HTTP+SSE (`:legacy_http_sse`, `:sse_mode`)

  `:legacy_http_sse` explicitly enables the standalone GET transport used by
  legacy MCP revisions. It defaults to `false`.

  `:sse_mode` is `:stream` (default) or `:oneshot`. The captured socket process
  serves the addressed Runtime session stream. `:oneshot` writes the handshake
  and any requested replay page, then returns. The deprecated GET handshake
  announces its POST alias; the Streamable HTTP GET uses a `connected` event.
  Neither mode starts a standalone global SSEHandler or session manager.
  Without the option, the `:arbor_mcp, :sse_mode` application environment
  decides, and the legacy `:arbor_mcp, :test_mode` flag makes it `:oneshot`;
  pass `sse_mode: :stream` to a test listener whose clients read the GET
  stream. A `:stream` GET lasts until the Runtime's `:request_timeout_ms`, and
  an ArborMCP client then opens it again with `Last-Event-ID`; if that GET is
  refused with 405, the client carries on POST-only.

  In the legacy Streamable HTTP revisions, a request that carries
  `_meta.progressToken`, from a client that accepts `text/event-stream`, owns
  its POST response stream, as with the TypeScript SDK's servers. Its progress
  and its callback's other notifications are written there ahead of the
  response. `initialize`, batches and requests without a progress token are
  answered with JSON; their callback's progress, log messages and list changes
  go to the session's own GET stream. Requests a callback sends to the client,
  such as `roots/list`, always use that GET stream. Without an open GET stream
  these return `{:error, :stream_closed}`. Those revisions say a disconnect
  SHOULD NOT be taken for a cancellation, so a legacy request whose connection
  goes away runs to its end, under its original deadline, and what it would
  have written is released; a client cancels with `notifications/cancelled`.

  MCP 2026-07-28 does not use that GET stream. A modern
  `subscriptions/listen` POST owns its SSE response directly. The response
  process closes its registry entry when the client disconnects and emits SSE
  comment keepalives every `:subscription_keepalive_interval_ms` milliseconds
  (default: `15_000`; set `:infinity` to disable).

  An ordinary modern request that opts into progress or request logs also owns
  its POST response stream. In either era a client accepts an event stream
  when its `Accept` header names `text/event-stream` with a quality above
  zero; `text/event-stream;q=0` refuses one, and a wildcard such as `*/*`
  gets JSON. `notifications/progress` and
  `notifications/message` are written only there, followed by one final
  JSON-RPC response that closes the stream. SSE comment keepalives are sent
  every `:request_keepalive_interval_ms` milliseconds (default: `15_000`;
  set `:infinity` to disable). A failed write, of a keepalive or of a
  notification, cancels that modern request's worker without affecting other
  requests or subscriptions. Closing the stream is how a modern client
  cancels, so a failed write, including one of the final response, ends the
  response without logging an error. The first write
  after a TCP peer closes usually succeeds, so a write-detected close is
  usually noticed within two intervals; Cowboy also cancels by terminating the
  request process when it sees the connection close. JSON responses do not
  send keepalives.

  Mount subscription authorizers are composed with the Runtime service policy;
  both must authorize. Mount queue, message-byte, aggregate-byte and lifetime
  limits may only narrow the root caps and original listener cutoff. Configure
  broader policies in the supervised Runtime descriptor, not on a mount.

  ### Session ids

  Session IDs are issued by the server. Client-supplied `mcp-session-id` (and
  legacy `x-session-id`) header values are validated and must identify an
  existing session bound to the same authorization identity. Values are at
  most 128 bytes from the character set
  `A-Z a-z 0-9 . _ ~ + / = -` (covering UUIDs and base64/base64url tokens).
  Invalid values are rejected with a `400` JSON-RPC error and are never
  echoed back.
  """

  @behaviour Plug

  import Plug.Conn, except: [send_resp: 3, send_chunked: 2, chunk: 2]
  require Logger

  alias Arbor.MCP.Authorization.AuthorizationServerMetadata
  alias Arbor.MCP.Authorization.ScopeValidator
  alias Arbor.MCP.Authorization.ServerGuard
  alias Arbor.MCP.Error.ProtocolError
  alias Arbor.MCP.FeatureFlags
  alias Arbor.MCP.HttpPlug.Configuration
  alias Arbor.MCP.HttpPlug.Core
  alias Arbor.MCP.HttpPlug.ModernStream
  alias Arbor.MCP.HttpPlug.RequestStream
  alias Arbor.MCP.HttpPlug.RuntimeSession
  alias Arbor.MCP.HttpPlug.RuntimeSessionStream
  alias Arbor.MCP.HttpPlug.RuntimeWriter
  alias Arbor.MCP.HttpPlug.SessionRegistry
  alias Arbor.MCP.HttpPlug.SSEHandler
  alias Arbor.MCP.Internal.{MessageValidator, VersionRegistry}
  alias Arbor.MCP.Plugs.ProtectedResourceMetadata
  alias Arbor.MCP.Protocol.{ErrorCodes, Methods}
  alias Arbor.MCP.Server.{AuthInfo, RequestContext, Subscriptions}
  alias Arbor.MCP.Server.Runtime

  alias Arbor.MCP.Server.Runtime.{
    HTTPGateway,
    HTTPNotificationTarget,
    HTTPWriterBinding,
    HTTPWriterRegistry,
    OutputCodec
  }

  alias Arbor.MCP.Transport.HTTP.RequestHeaders
  alias Arbor.RPC.{JSONRPC, LogSummary}
  alias Plug.Conn.Utils, as: ConnUtils

  @session_id_max_bytes 128

  # One piece of a request body under Bandit's HTTP/1; the body read timeout
  # is the wait for each.
  @body_read_piece_bytes 65_536

  # The time kept before a request's deadline to answer a body read that
  # gave up.
  @body_answer_reserve_ms 1_000

  # `cowboy_req:read_body/2` waits a second longer than the period it is
  # given, and a receive takes at most 2^32 - 1 ms.
  @cowboy_read_timeout_limit 0xFFFFFFFF - 1_000

  # RFC 9110 section 12.4.2: `weight = OWS ";" OWS "q=" qvalue`, with
  # `qvalue = ( "0" [ "." 0*3DIGIT ] ) / ( "1" [ "." 0*3("0") ] )`. ABNF
  # literals are case-insensitive, so `q` and `Q` name the weight.
  @weight ~r/\A[qQ]=(?:0(?:\.\d{0,3})?|1(?:\.0{0,3})?)\z/

  @doc """
  Initializes the plug with configuration options.
  """
  @impl Plug
  def init(opts) do
    Configuration.validate!(opts)
    protected_resource_metadata = protected_resource_metadata!(opts)

    legacy_http_sse = Keyword.get(opts, :legacy_http_sse, false)

    %{
      runtime: Keyword.get(opts, :runtime),
      handler_opts: Keyword.get(opts, :handler_opts, []),
      server_info: Keyword.get(opts, :server_info, %{name: "ex_mcp_server", version: "1.0.0"}),
      server_capabilities: Keyword.get(opts, :server_capabilities),
      protocol_mode: Keyword.get(opts, :protocol_mode),
      instructions: Keyword.get(opts, :instructions),
      request_state: Keyword.get(opts, :request_state),
      endpoint: Keyword.get(opts, :path, "/mcp"),
      max_input_requests: Keyword.get(opts, :max_input_requests, 16),
      max_mrtr_bytes: Keyword.get(opts, :max_mrtr_bytes, 1_048_576),
      require_replay_protection: Keyword.get(opts, :require_replay_protection, false),
      principal_id: Keyword.get(opts, :principal_id),
      client_principals: client_principals!(Keyword.get(opts, :client_principals, false)),
      tenant_id: Keyword.get(opts, :tenant_id),
      authorize_subscription_filter: Keyword.get(opts, :authorize_subscription_filter),
      authorize_subscription_publication: Keyword.get(opts, :authorize_subscription_publication),
      subscription_max_queue: Keyword.get(opts, :subscription_max_queue),
      subscription_max_message_bytes: Keyword.get(opts, :subscription_max_message_bytes),
      subscription_max_queue_bytes: Keyword.get(opts, :subscription_max_queue_bytes),
      subscription_max_lifetime_ms: Keyword.get(opts, :subscription_max_lifetime_ms),
      subscription_keepalive_interval_ms:
        subscription_keepalive_interval!(
          Keyword.get(opts, :subscription_keepalive_interval_ms, 15_000)
        ),
      request_keepalive_interval_ms:
        request_keepalive_interval!(Keyword.get(opts, :request_keepalive_interval_ms, 15_000)),
      legacy_http_sse: legacy_http_sse,
      legacy_http_sse_path:
        normalize_legacy_http_sse_path(Keyword.get(opts, :legacy_http_sse_path, "/sse")),
      legacy_http_sse_post_path:
        normalize_legacy_http_sse_path(Keyword.get(opts, :legacy_http_sse_post_path, "/message")),
      sse_mode: Keyword.get(opts, :sse_mode, default_sse_mode()),
      cors_enabled: Keyword.get(opts, :cors_enabled, false),
      allowed_origins: Keyword.get(opts, :allowed_origins, []),
      allowed_hosts: Keyword.get(opts, :allowed_hosts, :any),
      validate_origin: Keyword.get(opts, :validate_origin, true),
      body_limit: Keyword.get(opts, :body_limit, 1_000_000),
      body_read_timeout_ms: Keyword.get(opts, :body_read_timeout_ms, 15_000),
      oauth_enabled: Keyword.get(opts, :oauth_enabled, false),
      auth_config: Keyword.get(opts, :auth_config, %{}),
      # Keep the default data-only so `plug Arbor.MCP.HttpPlug, ...` can safely
      # escape initialized options into a module attribute at compile time.
      # A configured mapper may still be a function.
      scope_mapper: Keyword.get(opts, :scope_mapper),
      protected_resource_metadata: protected_resource_metadata
    }
  end

  defp protected_resource_metadata!(opts) do
    if Keyword.get(opts, :oauth_enabled, false) do
      auth_config = Keyword.get(opts, :auth_config, %{})
      resource = Keyword.get(opts, :resource) || Map.get(auth_config, :resource)

      authorization_servers =
        Keyword.get(opts, :authorization_servers) || Map.get(auth_config, :authorization_servers)

      metadata_opts = [
        resource: resource,
        authorization_servers: authorization_servers,
        scopes_supported: Keyword.get(opts, :scopes_supported, get_supported_scopes()),
        bearer_methods_supported: Keyword.get(opts, :bearer_methods_supported, ["header"])
      ]

      validate_protected_resource_uri!(resource, ":resource")

      unless is_list(authorization_servers) and authorization_servers != [] do
        raise ArgumentError,
              "OAuth-enabled Arbor.MCP.HttpPlug requires a non-empty :authorization_servers list"
      end

      Enum.each(
        authorization_servers,
        &validate_authorization_server_uri!/1
      )

      unless metadata_opts[:bearer_methods_supported] == ["header"] do
        raise ArgumentError,
              "OAuth-enabled Arbor.MCP.HttpPlug only supports bearer tokens in the Authorization header"
      end

      ProtectedResourceMetadata.init(metadata_opts)
    end
  end

  defp validate_protected_resource_uri!(value, option) when is_binary(value) do
    case URI.parse(value) do
      %URI{scheme: "https", host: host, fragment: nil, userinfo: nil}
      when is_binary(host) and host != "" ->
        if String.match?(value, ~r/[\x00-\x20\x7f]/u) do
          raise ArgumentError,
                "#{option} entries must not contain credentials, whitespace, or control characters"
        else
          :ok
        end

      _other ->
        raise ArgumentError, "#{option} entries must be absolute HTTPS URIs without fragments"
    end
  end

  defp validate_protected_resource_uri!(_value, option) do
    raise ArgumentError, "#{option} entries must be absolute HTTPS URIs without fragments"
  end

  defp validate_authorization_server_uri!(value) do
    validate_protected_resource_uri!(value, ":authorization_servers")

    if URI.parse(value).query do
      raise ArgumentError, ":authorization_servers entries must not contain query components"
    end
  end

  @doc """
  Attaches the auth info of a request a host plug authenticated, for handlers
  to read with `Arbor.MCP.Server.Context.auth_info/0`.

  Call it in a plug that runs before this one. With `oauth_enabled: true`, the
  token this plug validates is used instead. It doesn't change which principal
  a session or MRTR state belongs to; set `:principal_id` for that.
  """
  @spec put_auth_info(Plug.Conn.t(), AuthInfo.t()) :: Plug.Conn.t()
  def put_auth_info(%Plug.Conn{} = conn, %AuthInfo{} = auth_info),
    do: put_private(conn, :arbor_mcp_auth_info, auth_info)

  @doc """
  Processes HTTP connections for MCP protocol.

  Host validation (`:allowed_hosts`) runs before any routing so that DNS
  rebinding attempts are rejected before request processing.
  """
  @impl Plug
  def call(conn, opts) do
    Configuration.validate!(Map.to_list(opts), :request)
    conn = RuntimeWriter.capture(conn, Map.get(opts, :runtime))

    try do
      call_captured(conn, opts)
    after
      RuntimeWriter.retire(conn)
    end
  end

  defp call_captured(conn, opts) do
    opts = Map.put(opts, :http_endpoint, transport_endpoint(conn, opts))

    conn =
      if request_host_allowed?(conn, opts) do
        dispatch(conn, opts)
      else
        reject_disallowed_host(conn, opts)
      end

    # The plug owns the response for every request it receives, so stop the
    # pipeline here. Under a Phoenix/Plug `forward` this is a no-op; when the
    # plug is placed directly in an endpoint it keeps the router from running
    # against an already-sent conn.
    halt(conn)
  end

  # The host router supplies script_name. Caller headers, body metadata and
  # configured public endpoint values cannot author this private mount identity.
  # Relative legacy aliases share the same canonical forward domain.
  defp transport_endpoint(conn, opts) do
    logical = Map.get(opts, :endpoint, "/mcp")

    parts =
      case conn.script_name do
        [] ->
          split_path(logical)

        prefix ->
          prefix
      end

    :binary.copy("/" <> Enum.join(parts, "/"))
  end

  defp dispatch(conn, opts) do
    cond do
      modern_only_disallowed_method?(conn, opts) ->
        conn
        |> put_resp_header("allow", "POST")
        |> put_resp_content_type("application/json")
        |> send_resp(405, Jason.encode!(%{"error" => "Method not allowed"}))

      mounted_session_method?(conn, opts) ->
        handle_runtime_session_method(conn, opts)

      conn.method == "GET" and legacy_http_sse_path?(conn, opts) ->
        if legacy_http_sse_enabled?(opts) do
          handle_sse_connection(conn, legacy_sse_opts(conn, opts))
        else
          send_resp(conn, 404, "SSE not enabled")
        end

      true ->
        do_dispatch(conn.method, conn.path_info, conn, opts)
    end
  end

  defp modern_only_disallowed_method?(conn, %{protocol_mode: :modern_only} = opts) do
    conn.method in ["GET", "DELETE"] and session_transport_path?(conn, opts)
  end

  defp modern_only_disallowed_method?(conn, opts) do
    conn.method in ["GET", "DELETE"] and session_transport_path?(conn, opts) and
      modern_protocol_header?(conn)
  end

  defp session_transport_path?(conn, opts),
    do: mcp_endpoint_path?(conn, opts) or legacy_http_sse_path?(conn, opts)

  defp mounted_session_method?(conn, %{runtime: runtime} = opts) when not is_nil(runtime),
    do:
      conn.method == "DELETE" or
        (conn.method == "GET" and
           (mcp_endpoint_path?(conn, opts) or legacy_http_sse_path?(conn, opts)))

  defp mounted_session_method?(_conn, _opts), do: false

  defp handle_runtime_session_method(conn, opts) do
    if legacy_http_sse_path?(conn, opts) and not mcp_endpoint_path?(conn, opts) do
      cond do
        not legacy_http_sse_enabled?(opts) ->
          send_resp(conn, 404, "SSE not enabled")

        conn.method == "GET" ->
          handle_runtime_legacy_get(conn, opts)

        true ->
          handle_runtime_session_endpoint(conn, opts)
      end
    else
      handle_runtime_session_endpoint(conn, opts)
    end
  end

  defp handle_runtime_legacy_get(conn, opts) do
    if legacy_post_path_conflicts?(opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        400,
        Jason.encode!(
          JSONRPC.error(
            nil,
            ErrorCodes.invalid_request(),
            "Legacy SSE requires a distinct POST alias path"
          )
        )
      )
    else
      serve_runtime_legacy_get(conn, opts)
    end
  end

  defp legacy_post_path_conflicts?(opts) do
    post = split_path(Map.get(opts, :legacy_http_sse_post_path, "/message"))
    post == [] or post == split_path(Map.get(opts, :endpoint, "/mcp"))
  end

  defp serve_runtime_legacy_get(conn, opts) do
    request = %{"method" => "session/listen"}

    with :ok <- RuntimeWriter.current(conn),
         {:ok, reference} <- get_or_create_session_id(conn, :allow_new_session),
         {:ok, conn} <- validate_request_origin(conn, opts),
         {:ok, token_info} <- authorize_request(conn, request, opts),
         {:ok, resolved} <- resolve_mrtr_identity(conn, request, token_info, opts),
         {:ok, session} <-
           RuntimeSession.alias_get(
             RuntimeWriter.runtime(conn),
             RuntimeWriter.binding(conn),
             reference,
             session_metadata(resolved, token_info, :sse)
           ),
         :ok <- RuntimeWriter.current(conn),
         {:ok, cursor} <- runtime_replay_header(conn),
         {:ok, stream} <-
           RuntimeSessionStream.prepare_legacy(
             conn,
             session,
             cursor,
             opts.sse_mode,
             resolved.http_endpoint
           ) do
      endpoint =
        legacy_http_sse_post_uri(conn, opts) <>
          "?sessionId=" <>
          URI.encode_www_form(RuntimeSession.id(session))

      conn
      |> maybe_add_cors_headers(opts)
      |> add_protocol_version_header()
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("x-accel-buffering", "no")
      |> put_resp_header("cache-control", "no-cache")
      |> RuntimeSessionStream.serve(stream, {"endpoint", {:raw, endpoint}})
    else
      {:error, reason}
      when reason in [:unknown_cursor, :foreign_cursor, :cursor_evicted, :invalid_replay_header] ->
        reject_runtime_replay(conn, reason, opts)

      error ->
        reject_mcp_request(error, conn, opts, nil, nil, nil)
    end
  end

  defp reject_runtime_replay(conn, reason, opts) do
    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> send_resp(
      if(reason == :cursor_evicted, do: 410, else: 400),
      Jason.encode!(
        JSONRPC.error(nil, ErrorCodes.invalid_request(), "Invalid session replay request")
      )
    )
  end

  defp handle_runtime_session_endpoint(conn, opts) do
    request = %{
      "method" => if(conn.method == "GET", do: "session/listen", else: "session/delete")
    }

    with :ok <- RuntimeWriter.current(conn),
         {:ok, {:existing_session, id}} <- get_or_create_session_id(conn, request),
         {:ok, conn} <- validate_request_origin(conn, opts),
         {:ok, token_info} <- authorize_request(conn, request, opts),
         :ok <- RuntimeWriter.current(conn),
         {:ok, resolved} <- resolve_mrtr_identity(conn, request, token_info, opts),
         {:ok, session} <-
           RuntimeSession.addressed(
             RuntimeWriter.runtime(conn),
             RuntimeWriter.binding(conn),
             id,
             session_metadata(resolved, token_info, :http),
             conn.method == "GET"
           ),
         {:ok, conn} <- runtime_protocol_version(conn, request, session),
         :ok <- RuntimeWriter.current(conn) do
      conn = conn |> maybe_add_cors_headers(opts) |> add_protocol_version_header()
      serve_runtime_session_method(conn, resolved, session)
    else
      error -> reject_mcp_request(error, conn, opts, nil, nil, nil)
    end
  end

  defp serve_runtime_session_method(%{method: "DELETE"} = conn, _opts, session) do
    # The response is reserved while its entry authority is still valid. Its
    # session lease is separately checked by the store's final mutation guard.
    case RuntimeSession.delete(session, RuntimeWriter.binding(conn)) do
      {:ok, effect, _session} ->
        RuntimeWriter.perform(conn, effect, "", &Plug.Conn.send_resp(&1, 204, &2))

      _failure ->
        raise RuntimeWriter.AdmissionError
    end
  end

  defp serve_runtime_session_method(conn, opts, session) do
    with true <- accepts_event_stream?(conn) || {:error, :event_stream_required},
         {:ok, cursor} <- runtime_replay_header(conn),
         {:ok, stream} <- RuntimeSessionStream.prepare(conn, session, cursor, opts.sse_mode) do
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("x-accel-buffering", "no")
      |> put_resp_header("cache-control", "no-cache")
      |> RuntimeSessionStream.serve(stream)
    else
      {:error, reason}
      when reason in [
             :unknown_cursor,
             :foreign_cursor,
             :cursor_evicted,
             :invalid_replay_header,
             :event_stream_required
           ] ->
        status = if reason == :cursor_evicted, do: 410, else: 400

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          status,
          Jason.encode!(
            JSONRPC.error(nil, ErrorCodes.invalid_request(), "Invalid session replay request")
          )
        )

      error ->
        reject_mcp_request(error, conn, opts, nil, nil, nil)
    end
  end

  defp runtime_replay_header(conn) do
    case get_req_header(conn, "last-event-id") do
      [] -> {:ok, nil}
      [cursor] when byte_size(cursor) in 1..256 -> {:ok, cursor}
      _invalid -> {:error, :invalid_replay_header}
    end
  end

  # The MCP endpoint is the plug's mount root. `path_info` is relative to the
  # mount (Phoenix and Plug.Router `forward` strip the prefix into
  # `script_name`), so this holds wherever the plug is mounted. The `:path`
  # option is still honoured for plugs placed directly in an endpoint, where
  # nothing strips the prefix.
  defp mcp_endpoint_path?(conn, opts) do
    conn.path_info == [] or conn.path_info == split_path(Map.get(opts, :endpoint, "/mcp"))
  end

  defp do_dispatch("OPTIONS", _path, conn, opts) do
    Logger.debug("HttpPlug: OPTIONS request")

    if opts.cors_enabled do
      handle_cors_preflight(conn, opts)
    else
      send_resp(conn, 405, "Method not allowed")
    end
  end

  defp do_dispatch("GET", [".well-known", "oauth-protected-resource"], conn, opts) do
    if opts.oauth_enabled and protected_resource_path(opts) == [] do
      handle_well_known_resource(conn, opts)
    else
      send_resp(conn, 404, "Not Found")
    end
  end

  defp do_dispatch(
         "GET",
         [".well-known", "oauth-protected-resource" | resource_path],
         conn,
         opts
       ) do
    if opts.oauth_enabled and resource_path == protected_resource_path(opts) do
      handle_well_known_resource(conn, opts)
    else
      send_resp(conn, 404, "Not Found")
    end
  end

  defp do_dispatch("GET", [".well-known", "oauth-authorization-server"], conn, opts) do
    if opts.oauth_enabled do
      handle_authorization_server_metadata(conn, opts)
    else
      send_resp(conn, 404, "Not Found")
    end
  end

  # Handle POST to OAuth endpoints - these should return 404
  defp do_dispatch("POST", [".well-known", "oauth-authorization-server"], conn, _opts) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{error: "Not found"}))
  end

  defp do_dispatch("POST", [".well-known", "oauth-protected-resource"], conn, _opts) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{error: "Not found"}))
  end

  defp do_dispatch("POST", _path, conn, opts) do
    Logger.debug("HttpPlug: POST request to #{conn.request_path}")

    :telemetry.execute(
      [:arbor_mcp, :server, :http, :request],
      %{},
      %{method: conn.method, path: conn.request_path}
    )

    cond do
      legacy_http_sse_enabled?(opts) and legacy_http_sse_post_path?(conn, opts) and
          not mcp_endpoint_path?(conn, opts) ->
        if opts.runtime,
          do: handle_runtime_legacy_post(conn, opts),
          else: handle_legacy_http_sse_post(conn, opts)

      legacy_http_sse_post_path?(conn, opts) and not mcp_endpoint_path?(conn, opts) ->
        send_resp(conn, 404, "SSE not enabled")

      true ->
        handle_mcp_request(conn, opts)
    end
  end

  defp do_dispatch("DELETE", ["sse", session_id], conn, opts) do
    handle_session_delete(conn, session_id, opts, false)
  end

  defp do_dispatch("DELETE", ["mcp", "v1", "sse", session_id], conn, opts) do
    handle_session_delete(conn, session_id, opts, false)
  end

  # Per MCP spec, DELETE to the MCP endpoint with Mcp-Session-Id header terminates the session.
  defp do_dispatch("DELETE", _path, conn, opts) do
    case fetch_session_id_header(conn, "mcp-session-id") do
      {:ok, session_id} when is_binary(session_id) ->
        handle_session_delete(conn, session_id, opts, true)

      {:ok, nil} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(%{error: "Missing Mcp-Session-Id header"}))

      {:error, :invalid_session_id} ->
        reject_invalid_session_id(conn, opts)
    end
  end

  # Per MCP spec, SSE GET uses the same endpoint as POST.
  # Handle GET requests with Accept: text/event-stream on any path.
  defp do_dispatch("GET", _path, conn, opts) do
    if legacy_http_sse_enabled?(opts) and accepts_event_stream?(conn) and
         mcp_endpoint_path?(conn, opts) do
      handle_runtime_session_endpoint(conn, opts)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(404, Jason.encode!(%{error: "Not found"}))
    end
  end

  defp do_dispatch(_method, _path, conn, _opts) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{error: "Not found"}))
  end

  defp legacy_http_sse_enabled?(%{protocol_mode: :modern_only}), do: false

  defp legacy_http_sse_enabled?(opts) do
    Map.get(opts, :legacy_http_sse, Map.get(opts, :sse_enabled, false))
  end

  defp legacy_http_sse_path?(conn, opts) do
    conn.path_info in [
      split_path(Map.get(opts, :legacy_http_sse_path, "/sse")),
      ["mcp", "v1", "sse"]
    ]
  end

  defp legacy_http_sse_post_path?(conn, opts) do
    conn.path_info == split_path(Map.get(opts, :legacy_http_sse_post_path, "/message"))
  end

  defp split_path(path) do
    String.split(path, "/", trim: true)
  end

  defp normalize_legacy_http_sse_path("/" <> _rest = path), do: path
  defp normalize_legacy_http_sse_path(path) when is_binary(path), do: "/" <> path

  defp legacy_sse_opts(conn, opts) do
    endpoint = legacy_http_sse_post_uri(conn, opts)

    Map.put(opts, :initial_sse_event_builder, fn session_id ->
      {"endpoint", {:raw, endpoint <> "?sessionId=" <> URI.encode_www_form(session_id)}}
    end)
  end

  defp legacy_http_sse_post_uri(conn, opts) do
    scheme = Atom.to_string(conn.scheme)

    default_port? =
      (scheme == "http" and conn.port == 80) or (scheme == "https" and conn.port == 443)

    authority = if default_port?, do: conn.host, else: "#{conn.host}:#{conn.port}"

    mount_prefix =
      case conn.script_name do
        [] -> ""
        parts -> "/" <> Enum.join(parts, "/")
      end

    post_path = Map.get(opts, :legacy_http_sse_post_path, "/message")
    scheme <> "://" <> authority <> mount_prefix <> post_path
  end

  # CORS preflight handling
  defp handle_cors_preflight(conn, opts) do
    if origin_allowed?(conn, opts) do
      conn
      |> maybe_add_cors_headers(opts)
      |> put_resp_header("access-control-allow-methods", "GET, POST, DELETE, OPTIONS")
      |> put_resp_header(
        "access-control-allow-headers",
        "content-type, authorization, mcp-protocol-version, mcp-session-id"
      )
      |> put_resp_header("access-control-max-age", "86400")
      |> send_resp(200, "")
    else
      send_resp(conn, 403, "Origin not allowed")
    end
  end

  # Handle regular MCP JSON-RPC requests
  defp handle_mcp_request(conn, opts) do
    case validate_request_origin(conn, opts) do
      {:ok, conn} ->
        select_mcp_era(conn, opts)

      {:error, :origin_not_allowed} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(403, "Origin not allowed")
    end
  end

  defp select_mcp_era(conn, %{runtime: runtime} = opts) when not is_nil(runtime) do
    do_handle_runtime_mcp_request(conn, opts)
  end

  defp select_mcp_era(conn, opts) do
    Logger.debug("Handling MCP request, SSE enabled: #{opts.sse_enabled}")

    # Era selection happens before session allocation. Modern requests are
    # stateless and ignore legacy session/resumption headers; legacy requests
    # retain the existing session behavior.
    case read_or_cached_body(conn, opts) do
      {:ok, body, conn} ->
        conn = assign(conn, :raw_body, body)

        case parse_json(body) do
          {:ok, request} ->
            if modern_http_request?(conn, request) do
              do_handle_mcp_request(conn, opts, nil)
            else
              handle_legacy_mcp_request(conn, opts)
            end

          {:error, _reason} ->
            # Preserve the legacy error/session shape when no modern envelope
            # can be identified from an invalid body.
            handle_legacy_mcp_request(conn, opts)
        end

      {:error, reason, conn, rest} ->
        reject_request_body(conn, reason, rest, opts)

      {:error, reason} ->
        Logger.error("Failed to read MCP request body", reason: LogSummary.describe(reason))
        send_resp(conn, 400, "Invalid request body")
    end
  end

  defp handle_legacy_mcp_request(conn, opts) do
    with {:ok, body, conn} <- read_or_cached_body(conn, opts),
         {:ok, request} <- parse_json(body),
         {:ok, session_reference} <- get_or_create_session_id(conn, request) do
      do_handle_mcp_request(conn, opts, session_reference)
    else
      {:error, :session_required} -> reject_missing_session(conn, opts)
      {:error, :invalid_session_id} -> reject_invalid_session_id(conn, opts)
      # Preserve the existing parse/body error handling in do_handle_mcp_request.
      {:error, _reason} -> do_handle_mcp_request(conn, opts, nil)
      {:error, reason, conn, rest} -> reject_request_body(conn, reason, rest, opts)
    end
  end

  defp do_handle_mcp_request(conn, opts, session_reference) do
    session_id = session_reference_id(session_reference)
    session_manager = Map.get(opts, :session_manager, Arbor.MCP.SessionManager)

    with {:ok, conn} <- validate_request_origin(conn, opts),
         {:ok, body, conn} <- read_or_cached_body(conn, opts),
         {:ok, request} <- parse_json(body),
         conn = assign_request_protocol_version(conn, request),
         {:ok, conn} <-
           validate_protocol_version(conn, request, session_manager, session_id),
         :ok <- validate_modern_method(request),
         :ok <- validate_request_method_params(request),
         {:ok, token_info} <- authorize_request(conn, request, opts),
         {:ok, opts} <- resolve_handler_opts(conn, request, opts),
         {:ok, opts} <- resolve_mrtr_identity(conn, request, token_info, opts),
         {:ok, session_id} <-
           establish_request_session(
             session_manager,
             session_reference,
             request,
             session_metadata(opts, token_info, :http)
           ),
         :ok <- authorize_session_lifecycle(session_manager, session_id, request),
         :ok <- claim_request_id(session_manager, session_id, request),
         process_opts =
           opts
           |> Map.put(:session_id, session_id)
           |> Map.put(:request_headers, conn.req_headers),
         result <- process_or_open_request_stream(conn, request, process_opts),
         {:ok, result, conn} <-
           finalize_legacy_protocol_version(
             result,
             conn,
             request,
             session_manager,
             session_id
           ) do
      Logger.debug("MCP request processed", reply_shape: LogSummary.describe(result))

      case result do
        {:request_stream, request_id, process_fun} ->
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: 200, streaming: true, stream: :request}
          )

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> put_resp_header("content-type", "text/event-stream")
          |> put_resp_header("x-accel-buffering", "no")
          |> put_resp_header("cache-control", "no-cache")
          |> send_chunked(200)
          |> RequestStream.serve(request_id, opts, process_fun)

        {:subscription, entry} ->
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: 200, streaming: true}
          )

          subscription_options = subscription_options(opts)

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> put_resp_header("content-type", "text/event-stream")
          |> put_resp_header("x-accel-buffering", "no")
          |> put_resp_header("cache-control", "no-cache")
          |> send_chunked(200)
          |> ModernStream.serve(entry, opts, subscription_options)

        {:ok, response} ->
          # Per MCP spec, POST responses MUST contain the result in the body,
          # even when SSE is enabled. The SSE stream is for server-initiated
          # messages only (notifications, progress updates).
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: 200}
          )

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> maybe_put_session_header(session_id)
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(response))

        {:notification, _} ->
          # Notifications get 202 Accepted with no body
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: 202}
          )

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> maybe_put_session_header(session_id)
          |> send_resp(202, "")

        {:http_error, status, response} ->
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: status}
          )

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> maybe_put_session_header(session_id)
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(response))

        {:error, :no_response} ->
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: 500}
          )

          Logger.error("Handler did not provide a response",
            message_shape: LogSummary.describe(request)
          )

          error_response =
            JSONRPC.error(
              Map.get(request, "id"),
              ErrorCodes.internal_error(),
              "Internal error: no response from handler"
            )

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> maybe_put_session_header(session_id)
          |> put_resp_content_type("application/json")
          |> send_resp(500, Jason.encode!(error_response))

        {:error, reason} ->
          :telemetry.execute(
            [:arbor_mcp, :server, :http, :response],
            %{},
            %{status: 500}
          )

          Logger.error("Request processing error", reason: LogSummary.describe(reason))

          error_response =
            JSONRPC.error(
              Map.get(request, "id"),
              ErrorCodes.internal_error(),
              "Internal error"
            )

          conn
          |> maybe_add_cors_headers(opts)
          |> add_protocol_version_header()
          |> maybe_put_session_header(session_id)
          |> put_resp_content_type("application/json")
          |> send_resp(500, Jason.encode!(error_response))
      end
    else
      error ->
        reject_mcp_request(error, conn, opts, session_manager, session_id, session_reference)
    end
  end

  defp reject_mcp_request(
         {:error, :invalid_session_id},
         conn,
         opts,
         _manager,
         _id,
         _reference
       ),
       do: reject_invalid_session_id(conn, opts)

  defp reject_mcp_request(
         {:error, {:runtime_context_rejected, id, reason}},
         conn,
         opts,
         _manager,
         _session_id,
         _reference
       ) do
    response =
      case reason do
        %ProtocolError{} = error -> JSONRPC.error(id, error.code, error.message, error.data)
        _context -> RequestContext.error_response(reason, id, opts.protocol_mode)
      end

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(response))
  end

  defp reject_mcp_request(
         {:error, {:runtime_session_rejected, id, reason}},
         conn,
         opts,
         _manager,
         _session_id,
         _reference
       ),
       do: reject_mcp_request({:error, reason}, conn, opts, nil, id, {:existing_session, id})

  defp reject_mcp_request(
         {:error, {:header_mismatch, request_id, message}},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    error_response =
      JSONRPC.error(request_id, ErrorCodes.header_mismatch(), message)

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  defp reject_mcp_request(
         {:error, {:invalid_modern_metadata, request_id, field}},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    error_response =
      JSONRPC.error(
        request_id,
        ErrorCodes.invalid_params(),
        "Invalid request metadata",
        %{"field" => field, "reason" => "missing_required_field"}
      )

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  defp reject_mcp_request(
         {:error, {:unsupported_protocol_version, request_id, version}},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    # The same list, from the same source, the mount's validation uses.
    error_response =
      RequestContext.error_response(
        {:unsupported_protocol_version, version},
        request_id,
        opts.protocol_mode
      )

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  defp reject_mcp_request(
         {:error, {:modern_method_not_found, request_id}},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    error_response =
      JSONRPC.error(request_id, ErrorCodes.method_not_found(), "Method not found")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(error_response))
  end

  defp reject_mcp_request(
         {:error, {:protocol_version_mismatch, message, expected_version}},
         conn,
         opts,
         _session_manager,
         session_id,
         _session_reference
       ) do
    error_response =
      JSONRPC.error(
        nil,
        ErrorCodes.invalid_request(),
        message,
        %{"expectedVersion" => expected_version}
      )

    conn
    |> assign(:request_protocol_version, expected_version)
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> maybe_put_session_header(session_id)
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  defp reject_mcp_request(
         {:error, {:auth_error, {status, www_auth_header, body}}},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_header("www-authenticate", www_auth_header)
    |> send_resp(status, body)
  end

  defp reject_mcp_request(
         {:error, :oauth_guard_disabled},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> send_resp(500, Jason.encode!(Core.oauth_guard_disabled_error()))
  end

  defp reject_mcp_request(
         {:error, :scope_policy_missing},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    scope_policy_error_response(conn, opts)
  end

  defp reject_mcp_request(
         {:error, {:invalid_method_params, request_id, error}},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(JSONRPC.error(request_id, error)))
  end

  defp reject_mcp_request(
         {:error, reason},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       )
       when reason in [:session_not_found, :session_identity_mismatch] do
    reject_unknown_session(conn, opts)
  end

  defp reject_mcp_request(
         {:error, :session_not_initialized},
         conn,
         opts,
         _session_manager,
         _session_id,
         session_reference
       ) do
    session_lifecycle_rejection_response(
      conn,
      opts,
      session_reference_id(session_reference),
      nil,
      :session_not_initialized
    )
  end

  defp reject_mcp_request(
         {:error, reason},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       )
       when reason in [
              :session_limit_exceeded,
              :session_capacity_exhausted,
              :session_exists_or_limit_exceeded,
              :session_metadata_capacity_exhausted
            ] do
    session_limit_response(conn, opts)
  end

  defp reject_mcp_request(
         {:error, {:request_id_rejected, failed_session_id, request_id, reason, method}},
         conn,
         opts,
         session_manager,
         _session_id,
         _session_reference
       ) do
    handle_request_id_rejection(
      conn,
      opts,
      session_manager,
      failed_session_id,
      request_id,
      reason,
      method
    )
  end

  defp reject_mcp_request(
         {:error, {:session_lifecycle_rejected, request_id, reason}},
         conn,
         opts,
         _session_manager,
         session_id,
         _session_reference
       ) do
    session_lifecycle_rejection_response(conn, opts, session_id, request_id, reason)
  end

  defp reject_mcp_request(
         {:error, :session_required},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    reject_missing_session(conn, opts)
  end

  defp reject_mcp_request(
         {:error, :session_manager_unavailable},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    session_manager_unavailable_response(conn, opts)
  end

  defp reject_mcp_request(
         {:error, :origin_not_allowed},
         conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       ) do
    conn
    |> maybe_add_cors_headers(opts)
    |> send_resp(403, "Origin not allowed")
  end

  defp reject_mcp_request(
         {:error, :parse_error},
         conn,
         opts,
         _session_manager,
         session_id,
         _session_reference
       ) do
    error_response = JSONRPC.error(nil, ErrorCodes.parse_error(), "Parse error")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> maybe_put_session_header(session_id)
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  defp reject_mcp_request(
         {:error, :invalid_json_rpc_envelope},
         conn,
         opts,
         _session_manager,
         session_id,
         _session_reference
       ) do
    error_response = JSONRPC.error(nil, ErrorCodes.invalid_request(), "Invalid Request")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> maybe_put_session_header(session_id)
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  # The body step returns the conn it read with; the caller's conn is older.
  defp reject_mcp_request(
         {:error, reason, %Plug.Conn{} = conn, rest},
         _caller_conn,
         opts,
         _session_manager,
         _session_id,
         _session_reference
       )
       when reason in [:body_too_large, :body_read_timeout, :unreadable_body] do
    reject_request_body(conn, reason, rest, opts)
  end

  defp reject_mcp_request(
         {:error, reason},
         conn,
         opts,
         _session_manager,
         session_id,
         _session_reference
       ) do
    Logger.error("MCP request processing failed", reason: LogSummary.describe(reason))

    error_response = JSONRPC.error(nil, ErrorCodes.internal_error(), "Internal error")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> maybe_put_session_header(session_id)
    |> put_resp_content_type("application/json")
    |> send_resp(500, Jason.encode!(error_response))
  end

  defp do_handle_runtime_mcp_request(conn, opts) do
    runtime = RuntimeWriter.runtime(conn)
    binding = RuntimeWriter.binding(conn)

    with :ok <- RuntimeWriter.current(conn),
         {:ok, body, conn} <- read_or_cached_body(conn, opts),
         {:ok, request} <- runtime_json(body),
         conn = assign_request_protocol_version_runtime(conn, request),
         :ok <- runtime_route_policy(conn, request),
         :ok <- runtime_array_policy(conn, request, opts),
         :ok <- runtime_validate_methods(conn, request, opts),
         {:ok, token_info} <- authorize_request_runtime(conn, request, opts),
         :ok <- RuntimeWriter.current(conn),
         {:ok, resolved} <- resolve_handler_opts(conn, request, opts),
         :ok <- RuntimeWriter.current(conn),
         {:ok, resolved} <- resolve_mrtr_identity(conn, request, token_info, resolved),
         {:ok, reference} <- runtime_session_reference(conn, request),
         {:ok, session} <-
           RuntimeSession.prepare(
             runtime,
             binding,
             reference,
             request,
             session_metadata(resolved, token_info, :http)
           ),
         {:ok, conn} <- runtime_protocol_version(conn, request, session),
         :ok <- RuntimeWriter.current(conn),
         format = runtime_output_format(conn, request),
         conn = maybe_prepare_runtime_stream(conn, format, opts, session, request),
         {:ok, _token} <-
           HTTPGateway.submit(runtime, binding, request,
             format: format,
             dispatch_opts:
               resolved
               |> Map.put(:runtime_format, format)
               |> Map.put(:session_id, RuntimeSession.id(session))
               |> runtime_dispatch_opts(conn)
           ),
         wait = runtime_wait(conn, request, opts),
         {:ok, response, conn} <- await_runtime_output(conn, format, wait),
         :ok <- runtime_response_ready(response) do
      conn = maybe_prepare_runtime_response(conn, format, opts, session, request)

      case response do
        {:ok, effect, wire} ->
          write_runtime_output(conn, effect, wire, format, session, request, opts)

        {:listener, binding, listener, registration} ->
          Arbor.MCP.HttpPlug.RuntimeSubscriptionStream.serve(
            conn,
            binding,
            listener,
            registration,
            opts
          )
      end
    else
      {:stream_closed, conn} ->
        conn

      {:error, reason} = error
      when reason in [
             :http_invocation_closed,
             :http_output_busy,
             :http_frame_too_large,
             :server_busy,
             :handler_timeout,
             :runtime_unavailable,
             :request_too_large,
             :http_metadata_busy,
             :http_writer_unavailable
           ] ->
        _ = error
        raise RuntimeWriter.AdmissionError

      error ->
        reject_mcp_request(error, conn, opts, nil, nil, nil)
    end
  end

  defp runtime_response_ready({:ok, _effect, _wire}), do: :ok
  defp runtime_response_ready({:listener, _binding, _pid, _registration}), do: :ok
  defp runtime_response_ready(error), do: error

  defp maybe_prepare_runtime_stream(conn, :sse, opts, session, request) do
    conn
    |> prepare_runtime_response(opts, session, request)
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("x-accel-buffering", "no")
    |> put_resp_header("cache-control", "no-cache")
  end

  defp maybe_prepare_runtime_stream(conn, _format, _opts, _session, _request), do: conn

  defp maybe_prepare_runtime_response(conn, :sse, _opts, _session, _request), do: conn

  defp maybe_prepare_runtime_response(conn, _format, opts, session, request),
    do: prepare_runtime_response(conn, opts, session, request)

  defp prepare_runtime_response(conn, opts, session, request) do
    conn
    |> Plug.Conn.put_private(
      :arbor_mcp_http_initialization,
      not is_nil(RuntimeSession.initialization_request(request))
    )
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> maybe_put_session_header(RuntimeSession.id(session))
  end

  # Request keepalives find a closed modern stream, whose closure cancels the
  # request. The legacy revisions say a disconnect SHOULD NOT be taken for a
  # cancellation, so a legacy request's event stream gets none and runs to its
  # end. subscriptions/listen has its own keepalive once its listener is set
  # up, and its stream sends the SSE headers itself; a request keepalive
  # during a slow listener setup would send them first, so it gets none too.
  defp runtime_wait(conn, request, opts) do
    modern? = modern_http_request?(conn, request)

    %{
      keepalive: request_keepalive_interval(modern?, request, opts),
      request_id: wait_request_id(request),
      modern?: modern?
    }
  end

  defp request_keepalive_interval(false, _request, _opts), do: :infinity

  defp request_keepalive_interval(true, %{"method" => "subscriptions/listen"}, _opts),
    do: :infinity

  defp request_keepalive_interval(true, _request, opts), do: opts.request_keepalive_interval_ms

  # A terminal error may echo only an id the Runtime accepts; any other id is
  # an invalid request, and its error uses a null id.
  defp wait_request_id(%{"id" => id}) when is_binary(id) or is_integer(id), do: id
  defp wait_request_id(_request), do: nil

  # Every recursive call is a tail call: a request can wait through one
  # keepalive per interval for its whole deadline without growing its stack.
  defp await_runtime_output(conn, :sse, wait) do
    case RuntimeWriter.await(conn, wait.keepalive) do
      :idle -> keepalive_runtime_output(conn, wait)
      response -> sse_runtime_output(conn, response, wait)
    end
  end

  defp await_runtime_output(conn, _format, _wait),
    do: {:ok, RuntimeWriter.await(conn), conn}

  # Once a keepalive or notification has sent the SSE headers, only an output
  # frame can continue the response: no error status, JSON rejection or
  # subscription stream may send headers again.
  defp sse_runtime_output(%{state: :chunked} = conn, {:ok, _effect, _wire} = response, _wait),
    do: {:ok, response, conn}

  defp sse_runtime_output(%{state: :chunked} = conn, _closed, wait),
    do: end_closed_stream(conn, wait)

  defp sse_runtime_output(conn, response, _wait), do: {:ok, response, conn}

  # The invocation closed without an output frame (for example on Runtime
  # stop) after the stream's 200 went out. A connected client still gets a
  # terminal JSON-RPC error for its request instead of a truncated stream. The
  # writer registry admits no output for a closed invocation, so this single
  # fixed-size frame goes straight to the request's own socket, as an adapter
  # writes its own error response for a request that has not sent headers. A
  # failed write just ends the stream: the client is gone. Only a modern
  # request is cancelled with its stream; a legacy one runs to its end.
  defp end_closed_stream(conn, wait) do
    if wait.modern?, do: cancel_closed_request(conn)

    error =
      JSONRPC.error(wait.request_id, ErrorCodes.internal_error(), "Internal server error", %{
        "type" => "invocation_closed"
      })

    case chunk_terminal(conn, ["data: ", Jason.encode!(error), "\r\n\r\n"]) do
      {:ok, conn} -> {:stream_closed, conn}
      _failed -> {:stream_closed, conn}
    end
  end

  defp chunk_terminal(conn, frame) do
    Plug.Conn.chunk(conn, frame)
  catch
    _kind, _reason -> {:error, :http_write_uncertain}
  end

  defp keepalive_runtime_output(conn, wait) do
    case RuntimeWriter.request_keepalive(conn) do
      {:ok, conn} ->
        await_runtime_output(conn, :sse, wait)

      {:not_entered, conn} ->
        await_runtime_output(conn, :sse, wait)

      {:closed, conn} ->
        cancel_closed_request(conn)
        {:stream_closed, conn}

      {:raised, kind, reason, stacktrace} ->
        cancel_closed_request(conn)
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp cancel_closed_request(conn) do
    binding = RuntimeWriter.binding(conn)

    with {:ok, proof} <- HTTPWriterBinding.validate(binding, RuntimeWriter.runtime(conn)) do
      Runtime.cancel_scope(RuntimeWriter.runtime(conn), proof.scope)
    end

    HTTPWriterRegistry.retire(binding, :request_stream_closed)
  end

  defp runtime_json(body) do
    case Jason.decode(body) do
      {:ok, request} when is_map(request) or is_list(request) -> {:ok, request}
      {:ok, _value} -> {:error, :invalid_json_rpc_envelope}
      {:error, _reason} -> {:error, :parse_error}
    end
  end

  defp runtime_array_policy(conn, request, opts) when is_list(request) do
    if request == [] or opts.protocol_mode == :modern_only or modern_protocol_header?(conn) or
         Enum.any?(request, &modern_request_metadata?/1) or
         not RuntimeSession.valid_initialization_batch?(request),
       do: {:error, :invalid_json_rpc_envelope},
       else: :ok
  end

  defp runtime_array_policy(_conn, _request, _opts), do: :ok

  defp runtime_validate_methods(_conn, request, _opts) when is_list(request), do: :ok

  defp runtime_validate_methods(conn, request, opts) do
    with :ok <- validate_modern_method(request),
         :ok <- validate_request_method_params(request),
         :ok <- runtime_validate_headers(conn, request) do
      runtime_validate_context(request, opts)
    end
  end

  # RequestContext describes method calls and notifications. A response to an
  # already-addressed reverse request has no method or request metadata; its
  # envelope is validated here, then the original session/header/auth and
  # charged Gateway response boundaries still apply.
  defp runtime_validate_context(%{"jsonrpc" => "2.0", "id" => id} = response, opts)
       when (is_binary(id) or is_integer(id) or is_nil(id)) and
              not is_map_key(response, "method") do
    case MessageValidator.validate_response(response) do
      {:ok, _response} when opts.protocol_mode == :modern_only ->
        {:error,
         {:runtime_context_rejected, id, {:protocol_mode_mismatch, :modern_only, :legacy}}}

      {:ok, _response} ->
        :ok

      {:error, _invalid} ->
        {:error, :invalid_json_rpc_envelope}
    end
  end

  defp runtime_validate_context(request, opts) do
    with {:ok, context} <- RequestContext.from_message(request),
         :ok <- RequestContext.validate_protocol_mode(context, opts.protocol_mode),
         :ok <- RequestContext.validate_method(context) do
      :ok
    else
      {:error, reason} ->
        {:error, {:runtime_context_rejected, request["id"], reason}}
    end
  end

  defp runtime_validate_headers(conn, request) do
    if modern_http_request?(conn, request) do
      case validate_protocol_version(conn, request, nil, nil) do
        {:ok, _conn} -> :ok
        error -> error
      end
    else
      :ok
    end
  end

  defp authorize_request_runtime(conn, request, opts) when is_list(request) do
    Enum.reduce_while(request, {:ok, nil}, fn
      member, {:ok, _previous} when is_map(member) ->
        case authorize_request(conn, member, opts) do
          {:ok, token} -> {:cont, {:ok, token}}
          error -> {:halt, error}
        end

      _invalid, result ->
        {:cont, result}
    end)
  end

  defp authorize_request_runtime(conn, request, opts), do: authorize_request(conn, request, opts)

  defp assign_request_protocol_version_runtime(conn, request) when is_map(request),
    do: assign_request_protocol_version(conn, request)

  defp assign_request_protocol_version_runtime(conn, _batch), do: conn

  defp runtime_output_format(%{private: %{arbor_mcp_legacy_session: _id}}, _request),
    do: :legacy_sse

  defp runtime_output_format(conn, request) do
    if request_stream?(conn, request) or legacy_progress_stream?(conn, request),
      do: :sse,
      else: :json
  end

  # In the legacy Streamable HTTP revisions a server may answer a request's
  # POST with an event stream that carries the request's own notifications
  # ahead of its response, as the TypeScript SDK's servers do. A legacy
  # request that asks for progress, from a client that accepts an event
  # stream, gets one, so its progress doesn't depend on the session's GET
  # stream. `initialize` stays JSON, and a client that accepts only JSON keeps
  # the JSON answer with progress on its session GET stream. Modern requests
  # are decided by `request_stream?/2` alone.
  defp legacy_progress_stream?(
         conn,
         %{
           "id" => _id,
           "method" => method,
           "params" => %{"_meta" => %{"progressToken" => token}}
         } = request
       )
       when method != "initialize" and not is_nil(token) do
    not modern_http_request?(conn, request) and accepts_event_stream?(conn)
  end

  defp legacy_progress_stream?(_conn, _request), do: false

  defp runtime_route_policy(%{private: %{arbor_mcp_legacy_session: _id}} = conn, request) do
    members = if is_list(request), do: request, else: [request]

    if modern_protocol_header?(conn) or Enum.any?(members, &modern_request_metadata?/1),
      do: {:error, {:header_mismatch, nil, "Modern requests require the MCP POST endpoint"}},
      else: :ok
  end

  defp runtime_route_policy(_conn, _request), do: :ok

  defp runtime_session_reference(%{private: %{arbor_mcp_legacy_session: id}}, _request),
    do: {:ok, {:existing_session, id}}

  defp runtime_session_reference(conn, request) do
    if modern_http_request?(conn, request),
      do: {:ok, nil},
      else:
        get_or_create_session_id(conn, RuntimeSession.initialization_request(request) || request)
  end

  defp runtime_protocol_version(conn, request, session) do
    if is_list(request) and is_nil(RuntimeSession.initialization_request(request)) do
      validate_runtime_legacy_version(conn, request, session)
    else
      request = RuntimeSession.initialization_request(request) || request

      if modern_http_request?(conn, request) or request["method"] == "initialize",
        do: validate_protocol_version(conn, request, nil, nil),
        else: validate_runtime_legacy_version(conn, request, session)
    end
  end

  defp validate_runtime_legacy_version(conn, _request, session) do
    expected = RuntimeSession.version(session) || VersionRegistry.latest_version()

    case get_req_header(conn, "mcp-protocol-version") do
      [version] when is_binary(version) ->
        if compatible_legacy_http_header?(conn, version, expected),
          do: {:ok, assign(conn, :request_protocol_version, expected)},
          else:
            protocol_version_error(
              "MCP-Protocol-Version does not match the negotiated version.",
              expected
            )

      [] ->
        if FeatureFlags.enabled?(:protocol_version_header),
          do: protocol_version_error("Missing MCP-Protocol-Version header.", expected),
          else: {:ok, assign(conn, :request_protocol_version, expected)}

      _duplicate ->
        protocol_version_error("MCP-Protocol-Version header must occur exactly once.", expected)
    end
  end

  defp runtime_dispatch_opts(opts, conn) do
    keys = [
      :protocol_mode,
      :instructions,
      :request_state,
      :endpoint,
      :http_endpoint,
      :max_input_requests,
      :max_mrtr_bytes,
      :require_replay_protection,
      :principal_id,
      :tenant_id,
      :auth_info,
      :session_id,
      :oauth_enabled,
      :authorize_subscription_filter,
      :authorize_subscription_publication,
      :subscription_max_queue,
      :subscription_max_message_bytes,
      :subscription_max_queue_bytes,
      :subscription_max_lifetime_ms
    ]

    dispatch_opts =
      keys
      |> Enum.map(&{&1, Map.get(opts, &1)})
      |> Enum.reject(fn {key, value} -> key == :request_state and is_nil(value) end)

    dispatch_opts ++
      [
        application_context: opts.handler_opts,
        request_headers: conn.req_headers,
        http_expected_protocol_version: conn.assigns[:request_protocol_version],
        replay_cache: runtime_replay_cache(conn),
        request_notification_target: runtime_notification_target(opts, conn)
      ]
  end

  # A legacy JSON POST may publish progress to its own addressed session GET.
  # The POST still returns JSON. Stateless modern JSON has no session lease
  # and never borrows a legacy GET or another invocation's response stream.
  defp runtime_notification_target(%{runtime_format: :json}, conn) do
    runtime = RuntimeWriter.runtime(conn)
    binding = RuntimeWriter.binding(conn)

    with {:ok, %{lease: lease}} when not is_nil(lease) <-
           HTTPWriterBinding.validate(binding, runtime),
         {:ok, target} <-
           HTTPNotificationTarget.new(runtime, binding, :legacy_sse) do
      target
    else
      _closed -> nil
    end
  end

  defp runtime_notification_target(opts, conn) do
    case HTTPNotificationTarget.new(
           RuntimeWriter.runtime(conn),
           RuntimeWriter.binding(conn),
           opts.runtime_format
         ) do
      {:ok, target} -> target
      _closed -> nil
    end
  end

  defp runtime_replay_cache(conn) do
    case Arbor.MCP.Server.Runtime.service(RuntimeWriter.runtime(conn), :replay_cache) do
      {:ok, service} -> service
      _unavailable -> nil
    end
  end

  defp finalize_runtime_session(session, request, wire, conn) do
    response = if wire == "", do: nil, else: decode_runtime_wire(wire)
    RuntimeSession.finalize(session, request, response, conn.assigns[:request_protocol_version])
  end

  defp decode_runtime_wire("data: " <> framed),
    do: Jason.decode!(String.trim_trailing(framed, "\r\n\r\n"))

  defp decode_runtime_wire(wire), do: Jason.decode!(wire)

  defp write_runtime_output(conn, effect, wire, format, session, request, opts) do
    kind = HTTPWriterRegistry.kind(effect)

    if kind != :notification and finalize_runtime_session(session, request, wire, conn) != :ok,
      do: raise(RuntimeWriter.AdmissionError)

    initialization_error? = kind == :response and initialization_error?(request, wire)

    conn = if initialization_error?, do: suppress_session_header(conn), else: conn

    written = write_runtime_response(conn, effect, wire, format)
    if initialization_error?, do: RuntimeSession.terminate(session)

    case written do
      {:closed, conn} ->
        end_closed_request_stream(conn, kind, request)

      conn when kind == :notification ->
        continue_runtime_output(conn, format, session, request, opts)

      conn ->
        conn
    end
  end

  # A notification leaves the stream open for the request's next output.
  defp continue_runtime_output(conn, format, session, request, opts) do
    case await_runtime_output(conn, format, runtime_wait(conn, request, opts)) do
      {:ok, {:ok, effect, wire}, conn} ->
        write_runtime_output(conn, effect, wire, format, session, request, opts)

      {:stream_closed, conn} ->
        conn

      _closed ->
        raise RuntimeWriter.AdmissionError
    end
  end

  # The client closed the request's SSE stream, and a frame for it found the
  # stream gone. Closing the stream is how a modern client cancels, so the
  # response ends quietly, as after a failed keepalive. A notification's
  # failed frame cancels a modern request; a legacy one runs to its end, since
  # those revisions say a disconnect SHOULD NOT be taken for a cancellation.
  # After the final response there is nothing left to cancel.
  defp end_closed_request_stream(conn, :notification, request) do
    if modern_http_request?(conn, request), do: cancel_closed_request(conn)
    conn
  end

  defp end_closed_request_stream(conn, _response, _request), do: conn

  # Headers already sent with a chunked response cannot be withdrawn. No
  # streamed request is an initialize: a legacy initialize is answered with
  # JSON, and modern requests have none, so no session header is withdrawn.
  defp suppress_session_header(%{state: :chunked} = conn),
    do: assign(conn, :suppress_session_header, true)

  defp suppress_session_header(conn),
    do: conn |> assign(:suppress_session_header, true) |> delete_resp_header("mcp-session-id")

  defp initialization_error?(%{"method" => "initialize"}, wire) when wire != "",
    do: Map.has_key?(decode_runtime_wire(wire), "error")

  defp initialization_error?(requests, wire) when is_list(requests) and wire != "" do
    case RuntimeSession.initialization_request(requests) do
      nil ->
        false

      initial ->
        response = decode_runtime_wire(wire)

        not is_list(response) or
          Enum.any?(response, fn entry ->
            is_map(entry) and entry["id"] == initial["id"] and Map.has_key?(entry, "error")
          end)
    end
  end

  defp initialization_error?(_request, _wire), do: false

  defp write_runtime_response(conn, effect, "", _format),
    do: RuntimeWriter.perform(conn, effect, "", &send_accepted/2)

  # A successful deprecated POST acknowledges a durable replay commit. The
  # existing physical companion conservatively retains JSON bytes even though
  # the actual 202 body is empty. Terminal library failures have no replay
  # companion and use an explicit non-202 response without claiming durability.
  defp write_runtime_response(conn, effect, wire, :legacy_sse) do
    case HTTPWriterRegistry.response_primary(effect) do
      {:ok, primary} -> write_legacy_response(conn, effect, wire, primary)
      _uncertain -> raise RuntimeWriter.AdmissionError
    end
  end

  defp write_runtime_response(conn, effect, wire, :json) do
    conn = put_resp_content_type(conn, "application/json")
    status = runtime_json_status(conn, wire)
    RuntimeWriter.perform(conn, effect, wire, &Plug.Conn.send_resp(&1, status, &2))
  end

  # A modern request with a progress token selects an event stream, but its
  # headers go out only with its first write. When that write is the final
  # response and the method is one the server doesn't serve, the response is
  # still the 404 with a JSON body that the 2026-07-28 transport requires, as
  # for a request without the token.
  defp write_runtime_response(%{state: state} = conn, effect, "data: " <> framed = wire, :sse)
       when state != :chunked do
    body = String.trim_trailing(framed, "\r\n\r\n")

    if HTTPWriterRegistry.kind(effect) == :response and runtime_json_status(conn, body) == 404 do
      conn = put_resp_content_type(conn, "application/json")

      RuntimeWriter.perform(conn, effect, wire, fn conn, _wire ->
        Plug.Conn.send_resp(conn, 404, body)
      end)
    else
      write_runtime_stream_frame(conn, effect, wire)
    end
  end

  defp write_runtime_response(conn, effect, wire, :sse),
    do: write_runtime_stream_frame(conn, effect, wire)

  defp write_runtime_stream_frame(conn, effect, wire) do
    conn =
      if conn.state == :chunked do
        conn
      else
        conn
        |> put_resp_header("content-type", "text/event-stream")
        |> put_resp_header("x-accel-buffering", "no")
        |> put_resp_header("cache-control", "no-cache")
      end

    # A closed stream comes back as {:closed, conn}.
    with {:ok, conn} <- RuntimeWriter.stream_frame(conn, effect, wire), do: conn
  end

  # An empty output has nothing to add to a stream whose headers already went
  # out; the stream then ends when the plug returns.
  defp send_accepted(%{state: :chunked} = conn, _wire), do: conn
  defp send_accepted(conn, wire), do: Plug.Conn.send_resp(conn, 202, wire)

  defp write_legacy_response(conn, effect, wire, primary) do
    case Arbor.MCP.Server.Runtime.OutputTicket.session(primary) do
      nil ->
        conn = put_resp_content_type(conn, "application/json")
        RuntimeWriter.perform(conn, effect, wire, &Plug.Conn.send_resp(&1, 500, &2))

      _event ->
        case Arbor.MCP.SessionManager.RuntimeEvents.publish(primary) do
          :ok ->
            RuntimeWriter.perform(conn, effect, wire, fn conn, _charged_wire ->
              Plug.Conn.send_resp(conn, 202, "")
            end)

          _uncertain ->
            raise RuntimeWriter.AdmissionError
        end
    end
  end

  defp runtime_json_status(conn, wire) do
    case Jason.decode(wire) do
      {:ok, %{"error" => %{"code" => code}}} ->
        cond do
          get_in(Jason.decode!(wire), ["error", "data", "type"]) == "session_manager_unavailable" ->
            503

          conn.private[:arbor_mcp_http_initialization] ->
            500

          code in [ErrorCodes.header_mismatch(), ErrorCodes.missing_required_client_capability()] ->
            400

          code == ErrorCodes.method_not_found() and modern_protocol_header?(conn) ->
            404

          true ->
            200
        end

      _other ->
        200
    end
  end

  defp send_resp(conn, status, body), do: RuntimeWriter.send_resp(conn, status, body)
  defp send_chunked(conn, status), do: RuntimeWriter.send_chunked(conn, status)
  defp chunk(conn, body), do: RuntimeWriter.chunk(conn, body)

  defp session_reference_id({:existing_session, session_id}), do: session_id
  defp session_reference_id(_new_or_stateless), do: nil

  # Parse JSON and handle decode errors
  defp parse_json(body) do
    Core.parse_json(body)
  end

  defp modern_http_request?(conn, request) do
    modern_protocol_header?(conn) or modern_request_metadata?(request)
  end

  defp modern_protocol_header?(conn) do
    case get_req_header(conn, "mcp-protocol-version") do
      [version] -> VersionRegistry.modern?(version)
      _other -> false
    end
  end

  defp modern_request_metadata?(%{"params" => %{"_meta" => meta}}) when is_map(meta) do
    Map.has_key?(meta, "io.modelcontextprotocol/protocolVersion") or
      Map.has_key?(meta, "io.modelcontextprotocol/clientCapabilities")
  end

  defp modern_request_metadata?(_request), do: false

  # Allow upstream plugs (e.g., signature-verification auth pipelines) to
  # pre-read the request body and stash it in `conn.assigns[:raw_body]`.
  # When present, we use it instead of calling `read_body/1`, which would
  # otherwise return an empty body since the underlying adapter has already
  # been consumed. Falls back to normal `read_body/1` when no cached body
  # is present, preserving existing behaviour for callers that don't pre-read.
  defp read_or_cached_body(%Plug.Conn{assigns: %{raw_body: body}} = conn, opts)
       when is_binary(body) do
    body_limit = Map.get(opts, :body_limit, 1_000_000)

    if byte_size(body) <= body_limit do
      {:ok, body, conn}
    else
      {:error, :body_too_large, conn, :read_in_full}
    end
  end

  # The read asks for one byte past the limit: an adapter may stop at
  # `:length` before the body's end (Bandit's HTTP/2 does, without a
  # content-length), and may return a whole body longer than `:length`.
  # A body that is not read in full fails with the conn of the last read, so
  # that the answer goes out on the adapter's current state. A failed read
  # returns no conn, so its answer goes out on the conn from before the read.
  #
  # `:more` with more than the limit is a too large body. `:more` with no
  # more than the limit is a read that timed out: Bandit's HTTP/2 returns
  # what it has then. Its HTTP/1 raises and answers 408 itself, and
  # Plug.Cowboy reads again, for the same time each turn, until Cowboy's
  # idle timeout ends the connection.
  defp read_or_cached_body(conn, opts) do
    body_limit = Map.get(opts, :body_limit, 1_000_000)

    with {:ok, read_opts} <- runtime_read_options(conn, body_limit + 1) do
      case read_body(conn, adapter_read_options(conn, read_opts, body_limit, opts)) do
        {:ok, "", conn} ->
          parsed_json_body(conn, body_limit)

        {:ok, body, conn} when byte_size(body) <= body_limit ->
          {:ok, body, conn}

        {:ok, _body, conn} ->
          {:error, :body_too_large, conn, :read_in_full}

        {:more, partial, conn} when byte_size(partial) > body_limit ->
          {:error, :body_too_large, conn, :unread_rest}

        {:more, _partial, conn} ->
          {:error, :body_read_timeout, conn, :unread_rest}

        {:error, reason} ->
          Logger.warning("Failed to read MCP request body", reason: LogSummary.describe(reason))
          {:error, unread_body_reason(reason), conn, :unread_rest}
      end
    end
  end

  defp unread_body_reason(:timeout), do: :body_read_timeout
  defp unread_body_reason(_reason), do: :unreadable_body

  # Plug.Cowboy reads again while the bytes it has are no more than `:length`
  # and returns `:more` only once they exceed it. Asked for `:length` of one
  # byte past the limit, it would wait for another byte after exactly that
  # many had arrived, and a client that then waits for its 413 holds the
  # connection until Cowboy's idle timeout. So its `:length` is the limit
  # itself; `:read_length` still lets one read carry the byte past it.
  #
  # It also reads again after every `:read_timeout`, so that option cannot
  # end its read, and a shorter one only makes it ask Cowboy again (which
  # repeats a `100 Continue`). Its read keeps the time left to the request's
  # deadline, within what Cowboy's timer takes: Cowboy adds a second to it.
  defp adapter_read_options(
         %Plug.Conn{adapter: {Plug.Cowboy.Conn, _req}},
         read_opts,
         limit,
         _opts
       ) do
    read_opts
    |> Keyword.put(:length, limit)
    |> Keyword.replace_lazy(:read_timeout, &min(&1, @cowboy_read_timeout_limit))
  end

  # Bandit's HTTP/1 asks the socket for `:read_length` bytes at a time and
  # waits `:read_timeout` for each such piece. In one piece, the timeout
  # would bound the whole body, however steadily it arrives.
  defp adapter_read_options(%Plug.Conn{adapter: {Bandit.Adapter, _}}, read_opts, _limit, opts) do
    read_opts
    |> Keyword.update!(:read_length, &min(&1, @body_read_piece_bytes))
    |> body_read_timeout(opts)
  end

  defp adapter_read_options(_conn, read_opts, _limit, opts),
    do: body_read_timeout(read_opts, opts)

  # A read waits `:body_read_timeout_ms` for more of the body. No answer is
  # admitted after the request's deadline, so the wait ends a little before
  # it, where a read that gives up can still be answered 408: a second
  # before, or a quarter of the time left when that is less.
  defp body_read_timeout(read_opts, opts) do
    read_opts = Keyword.replace_lazy(read_opts, :read_timeout, &before_deadline/1)

    case Map.get(opts, :body_read_timeout_ms, 15_000) do
      :infinity -> read_opts
      timeout -> Keyword.update(read_opts, :read_timeout, timeout, &min(&1, timeout))
    end
  end

  defp before_deadline(remaining) do
    reserve = min(@body_answer_reserve_ms, div(remaining, 4))
    max(remaining - reserve, 1)
  end

  # Answers a request whose body is too large, did not arrive in time or
  # cannot be read. The connection closes only when `rest` is
  # `:unread_rest`: the unread part of
  # the body stays on it, so neither the server nor a proxy in front may read
  # the next request from it (RFC 9110, section 15.5.14), and without the
  # close Bandit would first wait for that part. A body that was read in
  # full, by the adapter or by an upstream plug, leaves the connection usable.
  defp reject_request_body(conn, :body_too_large, rest, opts),
    do: reject_with(conn, opts, rest, 413, "Request body too large")

  defp reject_request_body(conn, :body_read_timeout, rest, opts),
    do: reject_with(conn, opts, rest, 408, "Request timeout")

  defp reject_request_body(conn, :unreadable_body, rest, opts),
    do: reject_with(conn, opts, rest, 400, "Invalid request body")

  defp reject_with(conn, opts, rest, status, message) do
    conn
    |> maybe_add_cors_headers(opts)
    |> close_on_unread_rest(rest)
    |> send_resp(status, message)
  end

  # Only HTTP/1.x closes a connection with this header. HTTP/2 forbids it
  # (RFC 9113, section 8.2.2), and the server ends the stream there. Bandit
  # and Cowboy name HTTP/1.0 `:"HTTP/1.0"`, the Plug adapter type `:"HTTP/1"`.
  defp close_on_unread_rest(conn, :read_in_full), do: conn

  defp close_on_unread_rest(conn, :unread_rest) do
    if get_http_protocol(conn) in [:"HTTP/1", :"HTTP/1.0", :"HTTP/1.1"] do
      put_resp_header(conn, "connection", "close")
    else
      conn
    end
  end

  defp runtime_read_options(
         %Plug.Conn{private: %{arbor_mcp_http_binding: binding, arbor_mcp_runtime: runtime}},
         limit
       ) do
    with {:ok, proof} <- HTTPWriterBinding.validate(binding, runtime),
         remaining = proof.deadline - System.monotonic_time(:millisecond),
         true <- remaining > 0 do
      {:ok, [length: limit, read_length: limit, read_timeout: remaining]}
    else
      _expired -> {:error, :http_invocation_closed}
    end
  end

  defp runtime_read_options(_conn, limit), do: {:ok, [length: limit, read_length: limit]}

  defp parsed_json_body(
         %Plug.Conn{
           private: %{arbor_mcp_http_binding: _binding},
           body_params: %{"_json" => value} = params
         } = conn,
         limit
       )
       when map_size(params) == 1,
       do: encode_parsed_body(value, conn, limit)

  defp parsed_json_body(
         %Plug.Conn{body_params: %{"_json" => _value} = params} = conn,
         _body_limit
       )
       when map_size(params) == 1 do
    {:ok, "", conn}
  end

  defp parsed_json_body(%Plug.Conn{body_params: params} = conn, body_limit)
       when is_map(params) and not is_struct(params) and map_size(params) > 0 do
    if json_request?(conn) do
      encode_parsed_body(params, conn, body_limit)
    else
      {:ok, "", conn}
    end
  end

  defp parsed_json_body(conn, _body_limit), do: {:ok, "", conn}

  defp encode_parsed_body(
         params,
         %Plug.Conn{private: %{arbor_mcp_http_binding: binding, arbor_mcp_runtime: runtime}} =
           conn,
         body_limit
       ) do
    with {:ok, proof} <- HTTPWriterBinding.validate(binding, runtime),
         {:ok, %{wire: body}} <-
           OutputCodec.prepare(params,
             codec: :json,
             deadline: proof.deadline,
             max_frame_bytes: body_limit + 1,
             max_term_bytes: body_limit + 1
           ) do
      {:ok, body, conn}
    else
      {:error, reason} when reason in [:output_frame_too_large, :output_term_too_large] ->
        {:error, :body_too_large, conn, :read_in_full}

      _invalid ->
        {:error, :invalid_json_rpc_envelope}
    end
  end

  defp encode_parsed_body(params, conn, body_limit) do
    json_library = Application.get_env(:phoenix, :json_library, Jason)

    try do
      body = json_library.encode_to_iodata!(params) |> IO.iodata_to_binary()

      if byte_size(body) <= body_limit do
        {:ok, body, conn}
      else
        {:error, :body_too_large, conn, :read_in_full}
      end
    rescue
      _exception -> {:ok, "", conn}
    end
  end

  defp json_request?(conn) do
    case ConnUtils.content_type(List.first(get_req_header(conn, "content-type"), "")) do
      {:ok, "application", subtype, _params} ->
        subtype == "json" or String.ends_with?(subtype, "+json")

      _other ->
        false
    end
  end

  defp resolve_handler_opts(conn, request, opts) do
    handler_opts = Map.get(opts, :handler_opts, [])

    resolved =
      case handler_opts do
        fun when is_function(fun, 2) ->
          fun.(conn, request)

        fun when is_function(fun, 1) ->
          fun.(conn)

        {module, function, args} when is_atom(module) and is_atom(function) and is_list(args) ->
          apply(module, function, [conn, request | args])

        other ->
          other
      end

    {:ok, Map.put(opts, :handler_opts, resolved)}
  rescue
    _exception ->
      Logger.error("Failed to resolve MCP handler_opts")
      {:error, :handler_opts_failed}
  catch
    _kind, _reason -> {:error, :handler_opts_failed}
  end

  defp resolve_mrtr_identity(conn, request, token_info, opts) do
    with {:ok, principal} <- resolve_principal(conn, request, token_info, opts),
         tenant =
           resolve_identity_value(
             Map.get(opts, :tenant_id),
             conn,
             request,
             token_info,
             token_claim(token_info, ["tenant_id", :tenant_id, "tenant", :tenant])
           ),
         true <- is_nil(principal) or is_binary(principal),
         true <- is_nil(tenant) or is_binary(tenant) do
      {:ok,
       opts
       |> Map.put(:principal_id, principal)
       |> Map.put(:tenant_id, tenant)
       |> Map.put(:auth_info, auth_info(conn, token_info))}
    else
      false -> {:error, :invalid_mrtr_identity}
      {:error, {:auth_error, _response}} = refused -> refused
    end
  rescue
    _exception ->
      Logger.error("Failed to resolve MRTR identity")
      {:error, :invalid_mrtr_identity}
  end

  # A principal the host configures wins, whatever a resolver returns (nil
  # too). A literal `principal_id: nil` is no configuration at all, so a
  # config value that is unexpectedly nil can't drop the token's binding.
  defp resolve_principal(conn, request, token_info, %{principal_id: principal_id})
       when not is_nil(principal_id),
       do: {:ok, resolve_identity_value(principal_id, conn, request, token_info, nil)}

  defp resolve_principal(_conn, _request, token_info, opts) when is_map(token_info),
    do: token_principal(token_info, opts)

  defp resolve_principal(_conn, _request, _no_token, _opts), do: {:ok, nil}

  # The principal of a token this plug validated is its subject. RFC 9068 JWT
  # access tokens always carry `sub`, but an introspection response (RFC 7662)
  # may leave it out, and then nothing standard tells one user's token from
  # another user's of the same client, or from a client-credentials token. So
  # the client never stands in for a user: such a token is refused, unless the
  # host says with `client_principals: true` that its authorization server
  # leaves `sub` out only of client-credentials tokens. Client principals then
  # own the `client:` prefix, so a token whose subject uses it is refused, and
  # other subjects stay unprefixed.
  defp token_principal(token_info, opts) do
    case token_claim(token_info, ["sub", :sub, "principal_id", :principal_id]) do
      nil -> client_principal(token_info, opts)
      "" -> missing_subject(opts)
      "client:" <> _reserved when opts.client_principals == true -> reserved_subject(opts)
      subject -> {:ok, subject}
    end
  end

  # A token that names its resource owner (`username`) is a user's, so it
  # never gets its client's principal.
  defp client_principal(token_info, %{client_principals: true} = opts) do
    with nil <- token_claim(token_info, ["username", :username]),
         client_id when is_binary(client_id) and client_id != "" <-
           token_claim(token_info, ["client_id", :client_id]) do
      {:ok, "client:" <> client_id}
    else
      _user_or_no_client -> missing_subject(opts)
    end
  end

  defp client_principal(_token_info, opts), do: missing_subject(opts)

  defp missing_subject(opts) do
    Logger.warning(
      "Refused an OAuth access token without a subject (sub). Set :principal_id, or " <>
        "client_principals: true if the authorization server leaves sub out only of " <>
        "client-credentials tokens"
    )

    refuse_subject("The access token does not identify its subject.", opts)
  end

  defp reserved_subject(opts) do
    Logger.warning(
      "Refused an OAuth access token whose subject starts with client:, which " <>
        "client_principals: true reserves for client principals"
    )

    refuse_subject("The access token's subject is reserved for client principals.", opts)
  end

  defp refuse_subject(description, opts) do
    response =
      ServerGuard.invalid_token_response(
        description,
        Map.get(opts.auth_config, :realm, opts.server_info.name)
      )

    {:error, {:auth_error, add_resource_metadata(response, opts)}}
  end

  # A token validated here wins over auth info a host plug attached.
  defp auth_info(conn, token_info) when is_map(token_info) do
    token =
      case ServerGuard.extract_bearer_token(conn.req_headers) do
        {:ok, token} -> token
        {:error, _missing} -> nil
      end

    AuthInfo.from_claims(token, token_info)
  end

  defp auth_info(conn, _no_token), do: conn.private[:arbor_mcp_auth_info]

  defp resolve_identity_value(nil, _conn, _request, _token_info, fallback), do: fallback

  defp resolve_identity_value(fun, conn, request, token_info, _fallback)
       when is_function(fun, 3),
       do: fun.(conn, request, token_info)

  defp resolve_identity_value(fun, conn, request, _token_info, _fallback)
       when is_function(fun, 2),
       do: fun.(conn, request)

  defp resolve_identity_value(fun, conn, _request, _token_info, _fallback)
       when is_function(fun, 1),
       do: fun.(conn)

  defp resolve_identity_value({module, function, args}, conn, request, token_info, _fallback)
       when is_atom(module) and is_atom(function) and is_list(args),
       do: apply(module, function, [conn, request, token_info | args])

  defp resolve_identity_value(value, _conn, _request, _token_info, _fallback), do: value

  defp token_claim(token_info, keys) when is_map(token_info) do
    Enum.find_value(keys, &Map.get(token_info, &1))
  end

  defp token_claim(_token_info, _keys), do: nil

  # Handle session termination via DELETE request
  defp handle_session_delete(conn, session_id, opts, require_streamable_lifecycle?) do
    request = %{"method" => "session/delete"}

    with :ok <- validate_session_id_value(session_id),
         {:ok, conn} <- validate_request_origin(conn, opts),
         {:ok, token_info} <- authorize_request(conn, request, opts),
         {:ok, opts} <- resolve_mrtr_identity(conn, request, token_info, opts),
         {:ok, session_manager} <- ensure_session_manager(opts.session_manager),
         :ok <-
           ensure_delete_session(
             session_manager,
             session_id,
             session_metadata(opts, token_info, :http),
             require_streamable_lifecycle?
           ),
         {:ok, conn} <-
           validate_delete_protocol_version(
             conn,
             request,
             session_manager,
             session_id,
             require_streamable_lifecycle?
           ),
         :ok <- session_manager.terminate_session(session_id) do
      Arbor.MCP.SubscriptionRegistry.remove_session(session_id)

      # Try to stop the SSE handler if it exists
      case lookup_sse_handler(session_id) do
        {:ok, handler_pid} ->
          if Process.alive?(handler_pid) do
            SSEHandler.close(handler_pid)
          end

          cleanup_sse_handler(session_id)

        {:error, _} ->
          # Session not found in ETS, but that's OK
          :ok
      end

      conn
      |> maybe_add_cors_headers(opts)
      |> add_protocol_version_header()
      |> send_resp(204, "")
    else
      {:error, :invalid_session_id} ->
        reject_invalid_session_id(conn, opts)

      {:error, :session_manager_unavailable} ->
        session_manager_unavailable_response(conn, opts)

      {:error, {:auth_error, {status, www_auth_header, body}}} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> put_resp_header("www-authenticate", www_auth_header)
        |> send_resp(status, body)

      {:error, :oauth_guard_disabled} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> put_resp_content_type("application/json")
        |> send_resp(500, Jason.encode!(Core.oauth_guard_disabled_error()))

      {:error, :scope_policy_missing} ->
        scope_policy_error_response(conn, opts)

      {:error, :invalid_mrtr_identity} ->
        invalid_mrtr_identity_response(conn, opts)

      {:error, reason} when reason in [:session_not_found, :session_identity_mismatch] ->
        reject_unknown_session(conn, opts)

      {:error, :session_not_initialized} ->
        session_lifecycle_rejection_response(
          conn,
          opts,
          session_id,
          nil,
          :session_not_initialized
        )

      {:error, {:protocol_version_mismatch, message, expected_version}} ->
        error_response =
          JSONRPC.error(
            nil,
            ErrorCodes.invalid_request(),
            message,
            %{"expectedVersion" => expected_version}
          )

        conn
        |> assign(:request_protocol_version, expected_version)
        |> maybe_add_cors_headers(opts)
        |> add_protocol_version_header()
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(error_response))

      {:error, :origin_not_allowed} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(403, "Origin not allowed")
    end
  end

  defp ensure_delete_session(session_manager, session_id, metadata, true),
    do: ensure_initialized_session(session_manager, session_id, metadata)

  defp ensure_delete_session(session_manager, session_id, metadata, false),
    do: session_manager.ensure_session(session_id, metadata)

  defp validate_delete_protocol_version(conn, request, session_manager, session_id, true),
    do: validate_legacy_protocol_version(conn, request, session_manager, session_id)

  defp validate_delete_protocol_version(conn, _request, _manager, _session_id, false),
    do: {:ok, conn}

  # The deprecated 2024-11-05 transport receives client messages on the URI
  # announced by the initial `endpoint` event and sends JSON-RPC responses on
  # the already-open SSE stream.
  defp handle_runtime_legacy_post(conn, opts) do
    with {:ok, conn, id} <- fetch_legacy_http_sse_session(conn),
         :ok <- legacy_alias_reference(conn, id) do
      conn
      |> put_private(:arbor_mcp_legacy_session, id)
      |> handle_mcp_request(opts)
    else
      {:error, :invalid_session_id} -> reject_invalid_session_id(conn, opts)
    end
  end

  defp legacy_alias_reference(conn, id) do
    case get_or_create_session_id(conn, :allow_new_session) do
      {:ok, :new_session} -> :ok
      {:ok, {:existing_session, ^id}} -> :ok
      _invalid -> {:error, :invalid_session_id}
    end
  end

  defp handle_legacy_http_sse_post(conn, opts) do
    with {:ok, conn, session_id} <- fetch_legacy_http_sse_session(conn),
         {:ok, conn} <- validate_request_origin(conn, opts),
         {:ok, body, conn} <- read_or_cached_body(conn, opts),
         {:ok, request} <- parse_json(body),
         conn = assign_request_protocol_version(conn, request),
         {:ok, conn} <-
           validate_protocol_version(conn, request, opts.session_manager, session_id),
         :ok <- validate_request_method_params(request),
         {:ok, token_info} <- authorize_request(conn, request, opts),
         {:ok, opts} <- resolve_handler_opts(conn, request, opts),
         {:ok, opts} <- resolve_mrtr_identity(conn, request, token_info, opts),
         {:ok, session_manager} <- ensure_session_manager(opts.session_manager),
         :ok <-
           ensure_deprecated_request_session(
             session_manager,
             session_id,
             request,
             session_metadata(opts, token_info, :http)
           ),
         :ok <- authorize_session_lifecycle(session_manager, session_id, request),
         :ok <- claim_request_id(session_manager, session_id, request),
         {:ok, handler} <- fetch_legacy_http_sse_handler(session_id),
         true <- Process.alive?(handler),
         result <-
           process_mcp_request(
             request,
             opts
             |> Map.put(:session_id, session_id)
             |> Map.put(:request_headers, conn.req_headers)
           ),
         {:ok, result, conn} <-
           finalize_legacy_protocol_version(
             result,
             conn,
             request,
             session_manager,
             session_id
           ),
         :ok <-
           deliver_legacy_http_sse_result_with_rollback(
             handler,
             request,
             result,
             session_manager,
             session_id
           ) do
      conn
      |> maybe_add_cors_headers(opts)
      |> add_protocol_version_header()
      |> send_resp(202, "")
    else
      {:error, :invalid_session_id} ->
        reject_invalid_session_id(conn, opts)

      {:error, :legacy_session_not_found} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(404, "Legacy SSE session not found")

      {:error, reason} when reason in [:session_not_found, :session_identity_mismatch] ->
        reject_unknown_session(conn, opts)

      {:error, {:request_id_rejected, failed_session_id, request_id, reason, method}} ->
        handle_request_id_rejection(
          conn,
          opts,
          opts.session_manager,
          failed_session_id,
          request_id,
          reason,
          method
        )

      {:error, {:session_lifecycle_rejected, request_id, reason}} ->
        session_lifecycle_rejection_response(conn, opts, nil, request_id, reason)

      false ->
        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(404, "Legacy SSE session not found")

      {:error, {:auth_error, {status, www_auth_header, body}}} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> put_resp_header("www-authenticate", www_auth_header)
        |> send_resp(status, body)

      {:error, :scope_policy_missing} ->
        scope_policy_error_response(conn, opts)

      {:error, {:invalid_method_params, request_id, error}} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(JSONRPC.error(request_id, error)))

      {:error, {:protocol_version_mismatch, message, expected_version}} ->
        error_response =
          JSONRPC.error(
            nil,
            ErrorCodes.invalid_request(),
            message,
            %{"expectedVersion" => expected_version}
          )

        conn
        |> assign(:request_protocol_version, expected_version)
        |> maybe_add_cors_headers(opts)
        |> add_protocol_version_header()
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(error_response))

      {:error, :session_manager_unavailable} ->
        session_manager_unavailable_response(conn, opts)

      {:error, :origin_not_allowed} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(403, "Origin not allowed")

      {:error, reason, %Plug.Conn{} = conn, rest}
      when reason in [:body_too_large, :body_read_timeout, :unreadable_body] ->
        reject_request_body(conn, reason, rest, opts)

      {:error, reason} ->
        Logger.debug("Legacy HTTP+SSE POST rejected", reason: LogSummary.describe(reason))

        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(400, "Invalid legacy HTTP+SSE request")
    end
  end

  defp fetch_legacy_http_sse_session(conn) do
    conn = fetch_query_params(conn)

    case Map.get(conn.query_params, "sessionId") do
      session_id when is_binary(session_id) ->
        case validate_session_id_value(session_id) do
          :ok -> {:ok, conn, session_id}
          {:error, :invalid_session_id} = error -> error
        end

      _missing ->
        {:error, :invalid_session_id}
    end
  rescue
    Plug.Conn.InvalidQueryError -> {:error, :invalid_session_id}
  end

  defp fetch_legacy_http_sse_handler(session_id) do
    case lookup_sse_handler(session_id) do
      {:ok, handler} -> {:ok, handler}
      {:error, _reason} -> {:error, :legacy_session_not_found}
    end
  end

  defp deliver_legacy_http_sse_result_with_rollback(
         handler,
         request,
         result,
         session_manager,
         session_id
       ) do
    case deliver_legacy_http_sse_result(handler, request, result) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        if Map.get(request, "method") == "initialize" do
          cleanup_failed_initialization(session_manager, session_id)
        end

        error
    end
  end

  defp deliver_legacy_http_sse_result(_handler, _request, {:notification, _}), do: :ok

  defp deliver_legacy_http_sse_result(handler, _request, {:ok, response}) do
    deliver_legacy_http_sse_message(handler, response)
  end

  defp deliver_legacy_http_sse_result(handler, _request, {:http_error, _status, response}) do
    deliver_legacy_http_sse_message(handler, response)
  end

  defp deliver_legacy_http_sse_result(handler, request, {:error, reason}) do
    Logger.error("Legacy HTTP+SSE request processing error",
      reason: LogSummary.describe(reason)
    )

    response =
      JSONRPC.error(Map.get(request, "id"), ErrorCodes.internal_error(), "Internal error")

    deliver_legacy_http_sse_message(handler, response)
  end

  defp deliver_legacy_http_sse_result(handler, request, _unsupported_result) do
    response =
      JSONRPC.error(
        Map.get(request, "id"),
        ErrorCodes.invalid_request(),
        "Response streaming is not supported by the deprecated HTTP+SSE transport"
      )

    deliver_legacy_http_sse_message(handler, response)
  end

  defp deliver_legacy_http_sse_message(handler, response) do
    with :ok <- SSEHandler.request_send(handler) do
      SSEHandler.send_event(handler, "message", response)
    end
  catch
    :exit, _reason -> {:error, :legacy_session_not_found}
  end

  # Handle Server-Sent Events connections
  defp handle_sse_connection(conn, opts) do
    request = %{"method" => "session/listen"}
    deprecated_http_sse? = is_function(Map.get(opts, :initial_sse_event_builder), 1)
    session_request = if deprecated_http_sse?, do: :allow_new_session, else: request

    client_info = %{
      user_agent: get_req_header(conn, "user-agent") |> List.first(),
      origin: get_req_header(conn, "origin") |> List.first(),
      referer: get_req_header(conn, "referer") |> List.first(),
      remote_ip: get_peer_data(conn).address |> :inet.ntoa() |> to_string()
    }

    with {:ok, session_reference} <- get_or_create_session_id(conn, session_request),
         {:ok, conn} <- validate_request_origin(conn, opts),
         {:ok, token_info} <- authorize_request(conn, request, opts),
         {:ok, opts} <- resolve_mrtr_identity(conn, request, token_info, opts),
         {:ok, session_manager} <- ensure_session_manager(opts.session_manager),
         {:ok, session_id} <-
           establish_sse_session(
             session_manager,
             session_reference,
             session_metadata(opts, token_info, :sse, %{client_info: client_info}),
             deprecated_http_sse?
           ),
         {:ok, conn} <-
           validate_sse_session_lifecycle(
             conn,
             request,
             session_manager,
             session_id,
             deprecated_http_sse?
           ) do
      conn =
        conn
        |> maybe_add_cors_headers(opts)
        |> add_protocol_version_header()
        |> put_resp_header("content-type", "text/event-stream")
        |> put_resp_header("x-accel-buffering", "no")
        |> put_resp_header("cache-control", "no-cache")
        |> send_chunked(200)

      serve_sse(conn, session_id, session_manager, initial_sse_opts(opts, session_id))
    else
      {:error, :invalid_session_id} ->
        reject_invalid_session_id(conn, opts)

      {:error, {:auth_error, {status, www_auth_header, body}}} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> put_resp_header("www-authenticate", www_auth_header)
        |> send_resp(status, body)

      {:error, :scope_policy_missing} ->
        scope_policy_error_response(conn, opts)

      {:error, :oauth_guard_disabled} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> put_resp_content_type("application/json")
        |> send_resp(500, Jason.encode!(Core.oauth_guard_disabled_error()))

      {:error, :invalid_mrtr_identity} ->
        invalid_mrtr_identity_response(conn, opts)

      {:error, reason} when reason in [:session_not_found, :session_identity_mismatch] ->
        reject_unknown_session(conn, opts)

      {:error, :session_limit_exceeded} ->
        session_limit_response(conn, opts)

      {:error, :session_required} ->
        reject_missing_session(conn, opts)

      {:error, :session_not_initialized} ->
        session_lifecycle_rejection_response(
          conn,
          opts,
          nil,
          nil,
          :session_not_initialized
        )

      {:error, {:protocol_version_mismatch, message, expected_version}} ->
        error_response =
          JSONRPC.error(
            nil,
            ErrorCodes.invalid_request(),
            message,
            %{"expectedVersion" => expected_version}
          )

        conn
        |> assign(:request_protocol_version, expected_version)
        |> maybe_add_cors_headers(opts)
        |> add_protocol_version_header()
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(error_response))

      {:error, :session_manager_unavailable} ->
        session_manager_unavailable_response(conn, opts)

      {:error, :origin_not_allowed} ->
        conn
        |> maybe_add_cors_headers(opts)
        |> send_resp(403, "Origin not allowed")
    end
  end

  defp establish_sse_session(session_manager, :new_session, metadata, true) do
    create_session(session_manager, metadata)
  end

  defp establish_sse_session(_session_manager, :new_session, _metadata, false),
    do: {:error, :session_required}

  defp establish_sse_session(session_manager, {:existing_session, session_id}, metadata, legacy?) do
    result =
      if legacy? do
        session_manager.ensure_session(session_id, metadata)
      else
        ensure_initialized_session(session_manager, session_id, metadata)
      end

    case result do
      :ok -> {:ok, session_id}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, _reason -> {:error, :session_not_found}
  end

  defp validate_sse_session_lifecycle(conn, _request, _manager, _session_id, true),
    do: {:ok, conn}

  defp validate_sse_session_lifecycle(conn, request, session_manager, session_id, false) do
    validate_legacy_protocol_version(conn, request, session_manager, session_id)
  end

  defp initial_sse_opts(%{initial_sse_event_builder: builder} = opts, session_id)
       when is_function(builder, 1) do
    opts
    |> Map.delete(:initial_sse_event_builder)
    |> Map.put(:initial_sse_event, builder.(session_id))
  end

  defp initial_sse_opts(opts, _session_id), do: opts

  # `:sse_mode` decides how a GET SSE request is served:
  #
  #   * `:stream` (default) - start an `Arbor.MCP.HttpPlug.SSEHandler` and keep the
  #     request process alive for the lifetime of the stream
  #   * `:oneshot` - write a single `connected` event and return, for callers
  #     (harnesses, health checks) that only need the handshake
  #
  # The mode is resolved in `init/1`, so the request path below has no
  # environment lookups or test-only branches (audit L6). Opts maps that were
  # hand-built rather than produced by `init/1` have no `:sse_mode` key, so the
  # default is resolved once here for them.
  defp serve_sse(conn, session_id, session_manager, opts)
       when not is_map_key(opts, :sse_mode) do
    serve_sse(conn, session_id, session_manager, Map.put(opts, :sse_mode, default_sse_mode()))
  end

  defp serve_sse(conn, session_id, _session_manager, %{sse_mode: :oneshot} = opts) do
    {event_type, data} =
      Map.get(opts, :initial_sse_event, {"connected", %{session_id: session_id}})

    {:ok, conn} = chunk(conn, format_initial_sse_event(event_type, data))

    conn
  end

  defp serve_sse(conn, session_id, session_manager, opts) do
    # Use the SSE handler with backpressure control
    {:ok, handler} = SSEHandler.start_link(conn, session_id, opts)

    # Register with session manager
    session_manager.update_session(session_id, %{handler_pid: handler})

    # Also register in our simple ETS registry
    register_sse_handler(session_id, handler, session_manager)

    # Block until handler exits
    ref = Process.monitor(handler)

    receive do
      {:DOWN, ^ref, :process, ^handler, reason} ->
        # A disconnected GET stream does not terminate its MCP session. Keep
        # subscriptions and persisted events until explicit DELETE or TTL
        # cleanup so Last-Event-ID can resume the stream. Scoped cleanup avoids
        # removing a newer handler that superseded this one while it exited.
        cleanup_sse_handler(session_id, handler)

        Logger.debug("Legacy SSE handler exited",
          session_id_hash: LogSummary.fingerprint(session_id),
          reason: LogSummary.describe(reason)
        )

        conn
    end
  end

  defp format_initial_sse_event(event_type, {:raw, data}) do
    "event: #{event_type}\ndata: #{data}\n\n"
  end

  defp format_initial_sse_event(event_type, data) do
    "event: #{event_type}\ndata: #{Jason.encode!(data)}\n\n"
  end

  # Default SSE mode. `:arbor_mcp, :sse_mode` selects it explicitly; the legacy
  # `:arbor_mcp, :test_mode` flag is still honoured here (and only here) so
  # existing harnesses keep working.
  defp default_sse_mode do
    case Application.get_env(:arbor_mcp, :sse_mode) do
      mode when mode in [:stream, :oneshot] ->
        mode

      _unset ->
        if Application.get_env(:arbor_mcp, :test_mode, false), do: :oneshot, else: :stream
    end
  end

  # Retained standalone helpers require explicit host supervision. Mounted
  # execution cannot enter this legacy branch without an addressed Runtime.
  defp ensure_session_manager(Arbor.MCP.SessionManager) do
    if Process.whereis(Arbor.MCP.SessionManager) do
      {:ok, Arbor.MCP.SessionManager}
    else
      Logger.error(
        "Arbor.MCP.SessionManager is not running. Add Arbor.MCP.SessionManager " <>
          "to your explicit standalone supervision tree before " <>
          "serving MCP session requests."
      )

      {:error, :session_manager_unavailable}
    end
  end

  defp ensure_session_manager(session_manager), do: {:ok, session_manager}

  defp establish_request_session(_session_manager, nil, _request, _metadata), do: {:ok, nil}

  defp establish_request_session(session_manager, :new_session, _request, metadata) do
    with {:ok, session_manager} <- ensure_session_manager(session_manager) do
      create_session(session_manager, metadata)
    end
  end

  defp establish_request_session(
         session_manager,
         {:existing_session, session_id},
         %{"method" => "initialize"},
         metadata
       ) do
    with {:ok, session_manager} <- ensure_session_manager(session_manager),
         :ok <- session_manager.ensure_session(session_id, metadata) do
      {:ok, session_id}
    end
  catch
    :exit, _reason -> {:error, :session_not_found}
  end

  defp establish_request_session(
         session_manager,
         {:existing_session, session_id},
         request,
         metadata
       ) do
    with {:ok, session_manager} <- ensure_session_manager(session_manager),
         :ok <-
           normalize_initialized_session_result(
             ensure_initialized_session(session_manager, session_id, metadata),
             Map.get(request, "id")
           ) do
      {:ok, session_id}
    end
  catch
    :exit, _reason -> {:error, :session_not_found}
  end

  defp ensure_deprecated_request_session(
         session_manager,
         session_id,
         %{"method" => "initialize"},
         metadata
       ) do
    session_manager.ensure_session(session_id, metadata)
  end

  defp ensure_deprecated_request_session(session_manager, session_id, _request, metadata) do
    normalize_initialized_session_result(
      ensure_initialized_session(session_manager, session_id, metadata),
      nil
    )
  end

  defp normalize_initialized_session_result({:error, :session_not_initialized}, request_id),
    do: {:error, {:session_lifecycle_rejected, request_id, :session_not_initialized}}

  defp normalize_initialized_session_result(result, _request_id), do: result

  defp ensure_initialized_session(session_manager, session_id, metadata) do
    if is_atom(session_manager) and
         function_exported?(session_manager, :ensure_initialized_session, 2) do
      session_manager.ensure_initialized_session(session_id, metadata)
    else
      {:error, :session_manager_unavailable}
    end
  end

  # Notifications and modern stateless requests do not participate in legacy
  # session request-ID tracking. Valid request IDs are claimed atomically by
  # the session manager before any handler code runs.
  defp claim_request_id(_session_manager, nil, _request), do: :ok

  defp claim_request_id(session_manager, session_id, %{"id" => request_id} = request)
       when is_binary(request_id) or is_integer(request_id) do
    if is_atom(session_manager) and function_exported?(session_manager, :claim_request_id, 2) do
      case session_manager.claim_request_id(session_id, request_id) do
        :ok ->
          :ok

        {:error, reason} ->
          {:error,
           {:request_id_rejected, session_id, request_id, reason, Map.get(request, "method")}}

        _invalid ->
          {:error,
           {:request_id_rejected, session_id, request_id, :tracking_unavailable,
            Map.get(request, "method")}}
      end
    else
      {:error,
       {:request_id_rejected, session_id, request_id, :tracking_unavailable,
        Map.get(request, "method")}}
    end
  catch
    :exit, _reason ->
      {:error,
       {:request_id_rejected, session_id, request_id, :tracking_unavailable,
        Map.get(request, "method")}}
  end

  defp claim_request_id(_session_manager, _session_id, _notification_or_invalid_request), do: :ok

  defp authorize_session_lifecycle(_session_manager, nil, _request), do: :ok

  defp authorize_session_lifecycle(
         session_manager,
         session_id,
         %{"method" => "initialize"} = request
       ) do
    request_id = Map.get(request, "id")

    if is_atom(session_manager) and function_exported?(session_manager, :claim_initialization, 1) do
      case session_manager.claim_initialization(session_id) do
        :ok -> :ok
        {:error, :session_not_found} = error -> error
        {:error, reason} -> {:error, {:session_lifecycle_rejected, request_id, reason}}
        _invalid -> {:error, :session_manager_unavailable}
      end
    else
      {:error, :session_manager_unavailable}
    end
  catch
    :exit, _reason -> {:error, :session_not_found}
  end

  defp authorize_session_lifecycle(_session_manager, _session_id, _request), do: :ok

  defp session_metadata(opts, token_info, transport, extra \\ %{}) do
    %{
      transport: transport,
      transport_endpoint: Map.get(opts, :http_endpoint),
      principal_id: Map.get(opts, :principal_id),
      tenant_id: Map.get(opts, :tenant_id),
      issuer: token_claim(token_info, ["iss", :iss]),
      audience:
        token_claim(token_info, ["aud", :aud]) ||
          get_in(opts, [:protected_resource_metadata, :resource]),
      client_info: Map.get(extra, :client_info, %{})
    }
  end

  defp maybe_put_session_header(%{assigns: %{suppress_session_header: true}} = conn, _session_id),
    do: conn

  defp maybe_put_session_header(conn, session_id) when not is_binary(session_id), do: conn

  defp maybe_put_session_header(conn, session_id) do
    put_resp_header(conn, "mcp-session-id", session_id)
  end

  defp create_session(session_manager, metadata) do
    case session_manager.create_session(metadata) do
      session_id when is_binary(session_id) -> {:ok, session_id}
      {:error, :session_limit_exceeded} = error -> error
      _invalid -> {:error, :session_manager_unavailable}
    end
  catch
    :exit, _reason -> {:error, :session_manager_unavailable}
  end

  defp session_manager_unavailable_response(conn, opts) do
    error_response =
      JSONRPC.error(nil, ErrorCodes.internal_error(), "Service unavailable", %{
        "type" => "session_manager_unavailable"
      })

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> send_resp(503, Jason.encode!(error_response))
  end

  defp invalid_mrtr_identity_response(conn, opts) do
    error_response = JSONRPC.error(nil, ErrorCodes.internal_error(), "Internal error")

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> send_resp(500, Jason.encode!(error_response))
  end

  defp session_limit_response(conn, opts) do
    error_response =
      JSONRPC.error(nil, ErrorCodes.internal_error(), "Service unavailable", %{
        "type" => "session_capacity_exceeded"
      })

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_header("retry-after", "1")
    |> put_resp_content_type("application/json")
    |> send_resp(503, Jason.encode!(error_response))
  end

  defp request_id_rejection_response(conn, opts, session_id, request_id, reason) do
    {status, message, type} =
      case reason do
        :duplicate_request_id ->
          {400, "Request ID has already been used in this session", "duplicate_request_id"}

        reason when reason in [:request_id_limit_exceeded, :request_id_capacity_exhausted] ->
          {429, "Request ID tracking capacity exceeded", "request_id_capacity_exceeded"}

        _other ->
          {503, "Service unavailable", "request_id_tracking_unavailable"}
      end

    error_response =
      JSONRPC.error(request_id, ErrorCodes.invalid_request(), message, %{"type" => type})

    conn =
      conn
      |> maybe_add_cors_headers(opts)
      |> add_protocol_version_header()
      |> maybe_put_session_header(session_id)
      |> put_resp_content_type("application/json")

    conn = if status in [429, 503], do: put_resp_header(conn, "retry-after", "1"), else: conn
    send_resp(conn, status, Jason.encode!(error_response))
  end

  defp handle_request_id_rejection(
         conn,
         %{runtime: runtime} = opts,
         _session_manager,
         _session_id,
         request_id,
         reason,
         "initialize"
       )
       when not is_nil(runtime),
       do: request_id_rejection_response(conn, opts, nil, request_id, reason)

  defp handle_request_id_rejection(
         conn,
         opts,
         session_manager,
         session_id,
         request_id,
         reason,
         "initialize"
       ) do
    cleanup_failed_initialization(session_manager, session_id)
    request_id_rejection_response(conn, opts, nil, request_id, reason)
  end

  defp handle_request_id_rejection(
         conn,
         opts,
         _session_manager,
         session_id,
         request_id,
         reason,
         _method
       ) do
    request_id_rejection_response(conn, opts, session_id, request_id, reason)
  end

  defp session_lifecycle_rejection_response(conn, opts, session_id, request_id, reason) do
    {message, type} =
      case reason do
        :session_not_initialized ->
          {"Session initialization has not completed", "session_not_initialized"}

        :session_already_initialized ->
          {"Session is already initialized", "session_already_initialized"}

        :initialization_in_progress ->
          {"Session initialization is already in progress", "initialization_in_progress"}

        _other ->
          {"Session lifecycle request rejected", "session_lifecycle_rejected"}
      end

    response =
      JSONRPC.error(request_id, ErrorCodes.invalid_request(), message, %{"type" => type})

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> maybe_put_session_header(session_id)
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(response))
  end

  defp scope_policy_error_response(conn, opts) do
    body =
      Jason.encode!(%{
        "error" => "insufficient_scope",
        "error_description" => "No OAuth scope policy is configured for this MCP method"
      })

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> send_resp(403, body)
  end

  # Process MCP request using the configured handler
  defp process_or_open_request_stream(conn, request, opts) do
    if request_stream?(conn, request) do
      owner = self()

      process_fun = fn ->
        process_mcp_request(request, Map.put(opts, :request_notification_target, owner))
      end

      {:request_stream, Map.fetch!(request, "id"), process_fun}
    else
      process_mcp_request(request, opts)
    end
  end

  defp request_stream?(conn, %{"id" => _id, "params" => %{"_meta" => meta}})
       when is_map(meta) do
    stream_requested? =
      Map.has_key?(meta, "progressToken") or
        Map.has_key?(meta, "io.modelcontextprotocol/logLevel")

    modern_http_request?(conn, %{"params" => %{"_meta" => meta}}) and stream_requested? and
      accepts_event_stream?(conn)
  end

  defp request_stream?(_conn, _request), do: false

  # Whether the client accepts an event stream in either era: its Accept
  # header names `text/event-stream` with a quality above zero (RFC 9110
  # section 12.5.1), so `text/event-stream;q=0` refuses one. A wildcard such
  # as `*/*` or `text/*` doesn't opt in: the MCP spec asks clients to list
  # `text/event-stream` itself, and JSON is always a valid answer to a POST.
  # Commas and semicolons inside a quoted parameter value don't separate
  # anything, so a range's own `q` can't be cut off from it; a header with an
  # unterminated quoted string doesn't opt in.
  defp accepts_event_stream?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.any?(fn header ->
      case split_unquoted(header, ?,) do
        {:ok, ranges} -> Enum.any?(ranges, &event_stream_range?/1)
        :error -> false
      end
    end)
  end

  defp event_stream_range?(range) do
    with {:ok, [media | params]} <- split_unquoted(range, ?;),
         "text/event-stream" <- media |> trim_ows() |> String.downcase() do
      positive_quality?(quality(params))
    else
      _other -> false
    end
  end

  # The weight is the `q` parameter, and its grammar is exact (RFC 9110
  # section 12.4.2): `weight = OWS ";" OWS "q=" qvalue`, so optional
  # whitespace surrounds the whole parameter, never the name, the equals
  # sign or the value. A parameter named `q` — either case; ABNF literals
  # are case-insensitive — is the weight only when it matches that grammar
  # exactly. Any other spelling of one, a bare or empty `q`, whitespace
  # around the equals sign, a malformed or quoted qvalue, is a malformed
  # weight and makes the range unusable, so it doesn't opt in to an event
  # stream. So does a second `q` parameter, whatever either value says.
  # A range without a `q` parameter has quality 1.
  defp quality(params) do
    params
    |> Enum.map(&trim_ows/1)
    |> Enum.split_with(&q_parameter?/1)
    |> case do
      {[], _others} -> "1"
      {[param], _others} -> weight_value(param)
      {_several, _others} -> ""
    end
  end

  # A parameter's name, with optional whitespace around it removed, names the
  # weight when it is `q` in either case. A name so wrapped still fails the
  # grammar below, which allows no whitespace inside the parameter.
  defp q_parameter?(param) do
    param
    |> String.split("=", parts: 2)
    |> hd()
    |> trim_ows()
    |> String.downcase()
    |> Kernel.==("q")
  end

  # The whole parameter must match the weight grammar; the qvalue it carries
  # is everything after the equals sign. A `q` parameter that doesn't match
  # is malformed, so the empty qvalue makes its range unusable.
  defp weight_value(param) do
    case Regex.run(@weight, param) do
      [match] -> binary_part(match, 2, byte_size(match) - 2)
      nil -> ""
    end
  end

  # OWS, optional whitespace, is only SP or HTAB (RFC 9110 section 5.6.3).
  # Any other whitespace-like character, a no-break space for instance, is
  # part of what it sits in, so trimming it away here would change a value
  # the grammar below must judge.
  defp trim_ows(value), do: String.replace(value, ~r/\A[ \t]+|[ \t]+\z/, "")

  # A malformed qvalue, a quoted one included, makes its range unusable, so it
  # doesn't opt in either.
  defp positive_quality?(q) do
    Regex.match?(~r/\A(?:0(?:\.\d{0,3})?|1(?:\.0{0,3})?)\z/, q) and
      not Regex.match?(~r/\A0(?:\.0{0,3})?\z/, q)
  end

  # Splits a header value at `separator` outside quoted strings (RFC 9110
  # section 5.6.4). Inside one, a backslash escapes the next byte, so an
  # escaped quote doesn't end it.
  defp split_unquoted(value, separator), do: split_unquoted(value, separator, false, "", [])

  defp split_unquoted(<<>>, _separator, true, _part, _parts), do: :error

  defp split_unquoted(<<>>, _separator, false, part, parts),
    do: {:ok, Enum.reverse([part | parts])}

  defp split_unquoted(<<?\\, byte, rest::binary>>, separator, true, part, parts),
    do: split_unquoted(rest, separator, true, <<part::binary, ?\\, byte>>, parts)

  defp split_unquoted(<<?", rest::binary>>, separator, quoted?, part, parts),
    do: split_unquoted(rest, separator, not quoted?, <<part::binary, ?">>, parts)

  defp split_unquoted(<<byte, rest::binary>>, separator, false, part, parts)
       when byte == separator,
       do: split_unquoted(rest, separator, false, "", [part | parts])

  defp split_unquoted(<<byte, rest::binary>>, separator, quoted?, part, parts),
    do: split_unquoted(rest, separator, quoted?, <<part::binary, byte>>, parts)

  defp process_mcp_request(%{"method" => "subscriptions/listen"} = request, opts) do
    open_http_subscription(request, opts)
  end

  defp process_mcp_request(request, opts) do
    handler = opts.handler
    handler_opts = Map.get(opts, :handler_opts, [])
    server_info = opts.server_info

    case handler do
      nil ->
        {:error, :no_handler_configured}

      handler_module when is_atom(handler_module) ->
        # Use Arbor.MCP.MessageProcessor to process the request
        conn =
          Arbor.MCP.MessageProcessor.new(request,
            transport: :http,
            session_id: Map.get(opts, :session_id)
          )

        # Create a simple processor that delegates to the handler
        processed_conn =
          Arbor.MCP.MessageProcessor.process(conn, %{
            handler: handler_module,
            handler_opts: handler_opts,
            handler_call_timeout: Map.get(opts, :handler_call_timeout, 10_000),
            server_info: server_info,
            server_capabilities: Map.get(opts, :server_capabilities),
            protocol_mode: Map.get(opts, :protocol_mode),
            instructions: Map.get(opts, :instructions),
            request_state: Map.get(opts, :request_state),
            endpoint: Map.get(opts, :endpoint, "/mcp"),
            max_input_requests: Map.get(opts, :max_input_requests, 16),
            max_mrtr_bytes: Map.get(opts, :max_mrtr_bytes, 1_048_576),
            replay_cache: Map.get(opts, :replay_cache),
            require_replay_protection: Map.get(opts, :require_replay_protection, false),
            principal_id: Map.get(opts, :principal_id),
            tenant_id: Map.get(opts, :tenant_id),
            request_notification_target: Map.get(opts, :request_notification_target),
            request_headers: Map.get(opts, :request_headers, []),
            auth_info: Map.get(opts, :auth_info)
          })

        case processed_conn.response do
          nil ->
            # Check if this was a notification (no id field)
            if Map.get(request, "id") == nil do
              # Notifications don't get responses - return special marker
              {:notification, nil}
            else
              {:error, :no_response}
            end

          response ->
            processed_response(response, processed_conn.assigns)
        end

      handler_fun when is_function(handler_fun, 1) ->
        # Direct function handler
        case handler_fun.(request) do
          {:ok, response} -> {:ok, response}
          {:error, reason} -> {:error, reason}
          response when is_map(response) -> {:ok, response}
        end
    end
  end

  defp processed_response(
         %{"jsonrpc" => "2.0", "error" => _} = response,
         %{http_status: status}
       ) do
    {:http_error, status, response}
  end

  defp processed_response(response, _assigns), do: {:ok, response}

  defp open_http_subscription(request, opts) do
    id = Map.get(request, "id")
    params = Map.get(request, "params") || %{}

    with {:ok, context} <- RequestContext.from_message(request),
         :ok <- RequestContext.validate_protocol_mode(context, Map.get(opts, :protocol_mode)),
         :ok <- RequestContext.validate_method(context),
         :modern <- context.era,
         subscription_options = subscription_options(opts, context),
         {:ok, entry} <-
           Subscriptions.listen(
             id,
             Map.get(params, "notifications"),
             self(),
             subscription_options
           ) do
      {:subscription, entry}
    else
      {:error, reason} -> {:ok, subscription_error(id, reason)}
      _other -> {:ok, subscription_error(id, :modern_protocol_required)}
    end
  end

  defp subscription_options(opts, context) do
    opts
    |> Map.to_list()
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Keyword.put(:client_capabilities, context.client_capabilities)
    |> Subscriptions.runtime_options(Map.get(opts, :handler))
  end

  defp subscription_options(opts) do
    opts
    |> Map.to_list()
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Subscriptions.runtime_options(Map.get(opts, :handler))
  end

  defp subscription_error(id, %ProtocolError{} = error) do
    JSONRPC.error(id, error.code, error.message, error.data)
  end

  defp subscription_error(id, reason) do
    JSONRPC.error(id, ErrorCodes.invalid_params(), "Subscription request rejected", %{
      "reason" => subscription_reason(reason)
    })
  end

  defp subscription_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp subscription_reason(reason), do: inspect(reason)

  defp client_principals!(value) when is_boolean(value), do: value

  defp client_principals!(value) do
    raise ArgumentError, ":client_principals must be a boolean, got: #{inspect(value)}"
  end

  defp subscription_keepalive_interval!(:infinity), do: :infinity

  defp subscription_keepalive_interval!(interval)
       when is_integer(interval) and interval > 0,
       do: interval

  defp subscription_keepalive_interval!(interval) do
    raise ArgumentError,
          ":subscription_keepalive_interval_ms must be a positive integer or :infinity, " <>
            "got: #{inspect(interval)}"
  end

  defp request_keepalive_interval!(:infinity), do: :infinity

  defp request_keepalive_interval!(interval) when is_integer(interval) and interval > 0,
    do: interval

  defp request_keepalive_interval!(interval) do
    raise ArgumentError,
          ":request_keepalive_interval_ms must be a positive integer or :infinity, " <>
            "got: #{inspect(interval)}"
  end

  # Add CORS headers if enabled
  defp maybe_add_cors_headers(conn, %{cors_enabled: true} = opts) do
    case cors_response_origin(conn, opts) do
      nil ->
        conn

      origin ->
        conn
        |> put_resp_header("access-control-allow-origin", origin)
        |> put_resp_header("access-control-allow-methods", "GET, POST, DELETE, OPTIONS")
        |> put_resp_header(
          "access-control-allow-headers",
          "content-type, authorization, mcp-protocol-version, mcp-session-id"
        )
    end
  end

  defp maybe_add_cors_headers(conn, _opts), do: conn

  defp validate_request_origin(conn, %{validate_origin: false}), do: {:ok, conn}

  defp validate_request_origin(conn, opts) do
    if origin_allowed?(conn, opts), do: {:ok, conn}, else: {:error, :origin_not_allowed}
  end

  # Host-header allow-list (DNS rebinding protection). Prefers the raw Host
  # header — the literal value the client sent — and falls back to the
  # adapter-parsed conn.host when the header is absent (e.g. HTTP/2
  # :authority).
  defp request_host_allowed?(conn, opts) do
    Core.host_allowed?(request_host(conn), Map.get(opts, :allowed_hosts, :any))
  end

  defp request_host(conn) do
    case get_req_header(conn, "host") do
      [host | _] -> host
      [] -> conn.host
    end
  end

  # 421 Misdirected Request: the Host header does not match this server.
  defp reject_disallowed_host(conn, opts) do
    error_response = JSONRPC.error(nil, ErrorCodes.invalid_request(), "Host header not allowed")

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> send_resp(421, Jason.encode!(error_response))
  end

  defp origin_allowed?(conn, opts) do
    conn
    |> origin_context()
    |> Core.origin_allowed?(opts)
  end

  defp cors_response_origin(conn, %{allowed_origins: :any}) do
    conn
    |> origin_context()
    |> Core.cors_response_origin(%{allowed_origins: :any})
  end

  defp cors_response_origin(conn, opts) do
    conn
    |> origin_context()
    |> Core.cors_response_origin(opts)
  end

  defp request_origin(conn), do: get_req_header(conn, "origin") |> List.first()

  defp origin_context(conn) do
    %{
      origin: request_origin(conn),
      scheme: Atom.to_string(conn.scheme),
      host: conn.host,
      port: conn.port
    }
  end

  # A missing session header asks the server to issue an ID only during initialize.
  # A supplied ID is only a reference to an existing server-issued session.
  defp get_or_create_session_id(conn, request) do
    with {:ok, session_id} <- fetch_session_id_header(conn, "mcp-session-id"),
         {:ok, legacy_id} <- fetch_session_id_header(conn, "x-session-id") do
      case {session_id, legacy_id} do
        {nil, nil} -> missing_session_reference(request)
        {id, nil} -> {:ok, {:existing_session, id}}
        {nil, id} -> {:ok, {:existing_session, id}}
        {id, id} -> {:ok, {:existing_session, id}}
        {_mcp, _legacy} -> {:error, :invalid_session_id}
      end
    end
  end

  defp missing_session_reference(%{"method" => "initialize", "id" => _id}),
    do: {:ok, :new_session}

  defp missing_session_reference(:allow_new_session), do: {:ok, :new_session}

  defp missing_session_reference(_request), do: {:error, :session_required}

  defp fetch_session_id_header(conn, header) do
    case get_req_header(conn, header) do
      [] ->
        {:ok, nil}

      [value] ->
        if valid_session_id?(value) do
          {:ok, value}
        else
          {:error, :invalid_session_id}
        end

      _multiple ->
        {:error, :invalid_session_id}
    end
  end

  defp validate_session_id_value(session_id) do
    if valid_session_id?(session_id) do
      :ok
    else
      {:error, :invalid_session_id}
    end
  end

  # Client-supplied session ids are echoed back in response headers and used
  # as registry keys, so they are strictly validated: bounded length and the
  # printable token charset [A-Za-z0-9._~+/=-], covering UUID, hex, and
  # base64/base64url shapes.
  defp valid_session_id?(session_id) when is_binary(session_id) do
    byte_size(session_id) in 1..@session_id_max_bytes and
      valid_session_id_chars?(session_id)
  end

  defp valid_session_id_chars?(<<>>), do: true

  defp valid_session_id_chars?(<<c, rest::binary>>)
       when c in ?A..?Z or c in ?a..?z or c in ?0..?9 or c in [?., ?_, ?~, ?+, ?/, ?=, ?-] do
    valid_session_id_chars?(rest)
  end

  defp valid_session_id_chars?(_other), do: false

  # 400 response for malformed session ids. Deliberately does not echo the
  # offending value or set a session header.
  defp reject_invalid_session_id(conn, opts) do
    error_response = JSONRPC.error(nil, ErrorCodes.invalid_request(), "Invalid session ID")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  defp reject_unknown_session(conn, opts) do
    error_response = JSONRPC.error(nil, ErrorCodes.invalid_request(), "Session not found")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(error_response))
  end

  defp reject_missing_session(conn, opts) do
    error_response = JSONRPC.error(nil, ErrorCodes.invalid_request(), "Session ID required")

    conn
    |> maybe_add_cors_headers(opts)
    |> add_protocol_version_header()
    |> put_resp_content_type("application/json")
    |> send_resp(400, Jason.encode!(error_response))
  end

  # Register SSE handler for a session
  defp register_sse_handler(session_id, handler_pid, session_manager) do
    previous_handler =
      case SessionRegistry.lookup(session_id) do
        {:ok, previous} when previous != handler_pid -> previous
        _other -> nil
      end

    case SessionRegistry.register(session_id, handler_pid) do
      :ok ->
        :ok

      {:error, :registry_not_started} ->
        Logger.error(
          "Arbor.MCP.HttpPlug.SessionRegistry is not running; SSE handler cannot be registered. " <>
            "Ensure the :arbor_mcp application is started.",
          session_id_hash: LogSummary.fingerprint(session_id)
        )
    end

    # Also register with the configured session manager if available
    if function_exported?(session_manager, :update_session, 2) do
      session_manager.update_session(session_id, %{handler_pid: handler_pid})
    end

    # Only one standalone GET stream owns a legacy session. Register the new
    # handler first so the old handler's scoped terminate cleanup cannot erase
    # it, then close the superseded stream.
    if is_pid(previous_handler) and Process.alive?(previous_handler) do
      SSEHandler.close(previous_handler)
    end

    case SSEHandler.replay(handler_pid) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to replay legacy SSE events",
          session_id_hash: LogSummary.fingerprint(session_id),
          reason: LogSummary.describe(reason)
        )
    end
  end

  # Look up SSE handler for a session
  defp lookup_sse_handler(session_id) do
    SessionRegistry.lookup(session_id)
  end

  @doc """
  Publishes a resource update from an active HTTP handler callback.

  The addressed runtime, session epochs, forward mount and verified identity
  determine eligible subscribers. Events are durably accepted before this
  function returns; `delivered` counts accepted events for currently live
  session streams, not a client byte receipt. Disconnected sessions retain
  their event for replay. Calls outside a handler return `:no_request_context`.
  """
  @spec broadcast_resource_update(String.t()) ::
          %{
            subscribers: non_neg_integer(),
            delivered: non_neg_integer()
          }
          | {:error, term()}
  def broadcast_resource_update(uri) when is_binary(uri),
    do: Arbor.MCP.Server.Runtime.HTTPResources.broadcast(uri)

  # Clean up SSE handler registration
  defp cleanup_sse_handler(session_id) do
    SessionRegistry.unregister(session_id)
  end

  defp cleanup_sse_handler(session_id, handler_pid) do
    SessionRegistry.unregister(session_id, handler_pid)
  end

  # --- New Helper Functions ---

  defp validate_protocol_version(conn, request, session_manager, session_id) do
    if modern_http_request?(conn, request) do
      request_id = Map.get(request, "id")

      case RequestHeaders.protocol_version(request) do
        version when is_binary(version) ->
          with :ok <- RequestHeaders.validate(conn.req_headers, request),
               true <- VersionRegistry.known?(version) do
            {:ok, conn}
          else
            {:error, message} -> {:error, {:header_mismatch, request_id, message}}
            false -> {:error, {:unsupported_protocol_version, request_id, version}}
          end

        _missing_version ->
          case get_req_header(conn, "mcp-protocol-version") do
            [header_version] ->
              if VersionRegistry.modern?(header_version) do
                {:error,
                 {:invalid_modern_metadata, request_id, missing_modern_metadata_field(request)}}
              else
                {:error, {:header_mismatch, request_id, "Protocol version metadata is missing"}}
              end

            _missing_or_duplicated ->
              {:error, {:header_mismatch, request_id, "Protocol version metadata is missing"}}
          end
      end
    else
      validate_legacy_protocol_version(conn, request, session_manager, session_id)
    end
  end

  defp missing_modern_metadata_field(%{"params" => %{"_meta" => meta}}) when is_map(meta),
    do: "io.modelcontextprotocol/protocolVersion"

  defp missing_modern_metadata_field(_request), do: "_meta"

  # The legacy lifecycle negotiates its version in `initialize`; the HTTP
  # header is required only on subsequent requests. If a client nevertheless
  # sends the header during initialization, validate it and require it to agree
  # with the requested version so two conflicting protocol interpretations can
  # never reach the handler.
  defp validate_legacy_protocol_version(
         conn,
         %{"method" => "initialize"} = request,
         _session_manager,
         _session_id
       ) do
    requested_version = get_in(request, ["params", "protocolVersion"])
    response_version = supported_or_preferred_version(requested_version)

    case get_req_header(conn, "mcp-protocol-version") do
      [] ->
        {:ok, assign(conn, :request_protocol_version, response_version)}

      [version] when is_binary(version) ->
        cond do
          not VersionRegistry.supported?(version) ->
            protocol_version_error(
              "Unsupported MCP-Protocol-Version: #{version}. Server supports #{response_version}.",
              response_version
            )

          is_binary(requested_version) and version != requested_version ->
            protocol_version_error(
              "MCP-Protocol-Version header does not match initialize params.protocolVersion.",
              response_version
            )

          true ->
            {:ok, assign(conn, :request_protocol_version, response_version)}
        end

      _duplicated ->
        protocol_version_error(
          "MCP-Protocol-Version header must occur exactly once.",
          response_version
        )
    end
  end

  defp validate_legacy_protocol_version(conn, _request, session_manager, session_id) do
    expected_version =
      session_protocol_version(session_manager, session_id) || VersionRegistry.latest_version()

    case get_req_header(conn, "mcp-protocol-version") do
      [version] when is_binary(version) ->
        cond do
          not VersionRegistry.supported?(version) ->
            protocol_version_error(
              "Unsupported MCP-Protocol-Version: #{version}. Server supports #{expected_version}.",
              expected_version
            )

          is_binary(session_id) and
              not compatible_legacy_http_header?(conn, version, expected_version) ->
            protocol_version_error(
              "MCP-Protocol-Version #{version} does not match the negotiated version #{expected_version}.",
              expected_version
            )

          true ->
            request_version = if is_binary(session_id), do: expected_version, else: version
            {:ok, assign(conn, :request_protocol_version, request_version)}
        end

      [] ->
        if FeatureFlags.enabled?(:protocol_version_header) do
          protocol_version_error(
            "Missing MCP-Protocol-Version header. Server requires version #{expected_version}.",
            expected_version
          )
        else
          {:ok, assign(conn, :request_protocol_version, expected_version)}
        end

      _duplicated ->
        protocol_version_error(
          "MCP-Protocol-Version header must occur exactly once.",
          expected_version
        )
    end
  end

  # A supported header within the Streamable HTTP legacy family does not
  # renegotiate the initialized session. Keep its stored version authoritative.
  # The deprecated 2024 transport and modern per-request metadata keep their
  # existing independent version fences.
  defp compatible_legacy_http_header?(conn, version, expected) do
    family = ["2025-03-26", "2025-06-18", "2025-11-25"]

    VersionRegistry.supported?(version) and
      (version == expected or
         (not Map.has_key?(conn.private, :arbor_mcp_legacy_session) and
            version in family and expected in family))
  end

  defp protocol_version_error(message, expected_version) do
    {:error, {:protocol_version_mismatch, message, expected_version}}
  end

  defp supported_or_preferred_version(version) when is_binary(version) do
    if VersionRegistry.supported?(version),
      do: version,
      else: VersionRegistry.preferred_version()
  end

  defp supported_or_preferred_version(_missing), do: VersionRegistry.preferred_version()

  defp session_protocol_version(session_manager, session_id) when is_binary(session_id) do
    if is_atom(session_manager) and function_exported?(session_manager, :get_session, 1) do
      case session_manager.get_session(session_id) do
        {:ok, session} when is_map(session) ->
          Map.get(session, :protocol_version) || Map.get(session, "protocol_version")

        _missing ->
          nil
      end
    end
  catch
    :exit, _reason -> nil
  end

  defp session_protocol_version(_session_manager, _session_id), do: nil

  defp finalize_legacy_protocol_version(
         {:ok, %{"error" => _error}} = result,
         conn,
         %{"method" => "initialize"},
         session_manager,
         session_id
       ) do
    abort_session_initialization(result, conn, session_manager, session_id)
  end

  defp finalize_legacy_protocol_version(
         {:ok, %{error: _error}} = result,
         conn,
         %{"method" => "initialize"},
         session_manager,
         session_id
       ) do
    abort_session_initialization(result, conn, session_manager, session_id)
  end

  defp finalize_legacy_protocol_version(
         {:ok, response} = result,
         conn,
         %{"method" => "initialize"},
         session_manager,
         session_id
       ) do
    version = initialize_response_version(response)
    expected_version = conn.assigns[:request_protocol_version]

    with true <- VersionRegistry.supported?(version) and version == expected_version,
         :ok <- complete_session_initialization(session_manager, session_id, version) do
      {:ok, result, assign(conn, :request_protocol_version, version)}
    else
      false -> fail_session_initialization(conn, session_manager, session_id)
      {:error, _reason} -> fail_session_initialization(conn, session_manager, session_id)
    end
  end

  defp finalize_legacy_protocol_version(
         result,
         conn,
         %{"method" => "initialize"},
         session_manager,
         session_id
       ) do
    abort_session_initialization(result, conn, session_manager, session_id)
  end

  defp finalize_legacy_protocol_version(result, conn, _request, _session_manager, _session_id),
    do: {:ok, result, conn}

  defp initialize_response_version(%{"result" => result}) when is_map(result),
    do: Map.get(result, "protocolVersion") || Map.get(result, :protocolVersion)

  defp initialize_response_version(%{result: result}) when is_map(result),
    do: Map.get(result, "protocolVersion") || Map.get(result, :protocolVersion)

  defp initialize_response_version(_response), do: nil

  defp complete_session_initialization(_session_manager, nil, _version), do: :ok

  defp complete_session_initialization(session_manager, session_id, version) do
    if is_atom(session_manager) and
         function_exported?(session_manager, :complete_initialization, 2) do
      case session_manager.complete_initialization(session_id, version) do
        :ok -> :ok
        other -> {:error, other}
      end
    else
      {:error, :unsupported_session_manager}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp abort_session_initialization(result, conn, session_manager, session_id) do
    cleanup_failed_initialization(session_manager, session_id)

    {:ok, result, assign(conn, :suppress_session_header, true)}
  catch
    :exit, _reason -> {:ok, result, assign(conn, :suppress_session_header, true)}
  end

  defp fail_session_initialization(_conn, session_manager, session_id) do
    cleanup_failed_initialization(session_manager, session_id)
    {:error, :session_manager_unavailable}
  catch
    :exit, _reason -> {:error, :session_manager_unavailable}
  end

  defp cleanup_failed_initialization(session_manager, session_id) do
    if is_binary(session_id) and is_atom(session_manager) and
         function_exported?(session_manager, :terminate_session, 1) do
      _ = session_manager.terminate_session(session_id)
    end

    case lookup_sse_handler(session_id) do
      {:ok, handler} ->
        if Process.alive?(handler), do: SSEHandler.close(handler)
        cleanup_sse_handler(session_id, handler)

      {:error, _reason} ->
        :ok
    end
  end

  defp validate_modern_method(request) do
    version = RequestHeaders.protocol_version(request)
    method = Map.get(request, "method")

    if VersionRegistry.modern?(version) do
      known? =
        Enum.any?(Methods.rows(), fn {known, _min, _max, _kind, _handlers} -> known == method end)

      # Reject protocol methods that are unavailable in the negotiated era,
      # while leaving explicitly implemented extension methods dispatchable.
      if not known? or Methods.available?(method, version),
        do: :ok,
        else: {:error, {:modern_method_not_found, Map.get(request, "id")}}
    else
      :ok
    end
  end

  defp validate_request_method_params(request) do
    method = Map.get(request, "method")
    params = if Map.has_key?(request, "params"), do: Map.get(request, "params"), else: %{}

    case MessageValidator.validate_method_params(method, params) do
      :ok -> :ok
      {:error, error} -> {:error, {:invalid_method_params, Map.get(request, "id"), error}}
    end
  end

  defp assign_request_protocol_version(conn, request) do
    case RequestHeaders.protocol_version(request) do
      version when is_binary(version) -> assign(conn, :request_protocol_version, version)
      _missing -> conn
    end
  end

  defp authorize_request(conn, request, opts) do
    if opts.oauth_enabled do
      # Set default realm if not provided in config
      auth_config =
        if Map.has_key?(opts.auth_config, :realm) do
          opts.auth_config
        else
          Map.put(opts.auth_config, :realm, opts.server_info.name)
        end

      case ScopeValidator.get_required_scopes(request, opts.scope_mapper) do
        {:error, reason} ->
          Logger.warning("OAuth scope policy rejected MCP method", reason: reason)
          {:error, :scope_policy_missing}

        required_scopes ->
          case ServerGuard.authorize(conn.req_headers, required_scopes, auth_config) do
            {:ok, token_info} ->
              {:ok, token_info}

            {:error, error_response} ->
              {:error, {:auth_error, add_resource_metadata(error_response, opts)}}

            :ok ->
              # ServerGuard returns :ok only when the global OAuth feature flag is
              # disabled. If this plug opted into OAuth, fail closed instead of
              # silently allowing unauthenticated MCP requests.
              {:error, :oauth_guard_disabled}
          end
      end
    else
      {:ok, nil}
    end
  end

  defp add_resource_metadata({status, challenge, body}, opts) do
    parameter = ~s(resource_metadata="#{resource_metadata_uri(opts)}")

    challenge =
      if String.contains?(challenge, "resource_metadata="),
        do: challenge,
        else: challenge <> ", " <> parameter

    {status, challenge, body}
  end

  defp resource_metadata_uri(opts) do
    resource = opts.protected_resource_metadata.resource
    uri = URI.parse(resource)
    path = String.trim_trailing(uri.path || "", "/")

    %URI{
      uri
      | path: "/.well-known/oauth-protected-resource" <> path,
        query: nil,
        fragment: nil
    }
    |> URI.to_string()
  end

  defp protected_resource_path(opts) do
    opts.protected_resource_metadata.resource
    |> URI.parse()
    |> Map.get(:path)
    |> then(&split_path(&1 || "/"))
  end

  defp handle_well_known_resource(conn, opts) do
    metadata = ProtectedResourceMetadata.build_metadata(opts.protected_resource_metadata)

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "public, max-age=3600")
    |> send_resp(200, Jason.encode!(metadata))
  end

  defp handle_authorization_server_metadata(conn, opts) do
    metadata = AuthorizationServerMetadata.build_metadata()

    conn
    |> maybe_add_cors_headers(opts)
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "public, max-age=3600")
    |> send_resp(200, Jason.encode!(metadata))
  rescue
    e in ArgumentError ->
      Logger.error(
        "OAuth authorization server metadata configuration error: #{Exception.message(e)}"
      )

      error_response = %{
        "error" => "server_error",
        "error_description" => "Authorization server metadata is not properly configured"
      }

      conn
      |> maybe_add_cors_headers(opts)
      |> put_resp_content_type("application/json")
      |> send_resp(500, Jason.encode!(error_response))
  end

  defp get_supported_scopes do
    ScopeValidator.get_all_static_scopes()
  end

  # Per MCP spec, all responses MUST include the mcp-protocol-version header.
  defp add_protocol_version_header(conn) do
    version = conn.assigns[:request_protocol_version] || VersionRegistry.latest_version()
    put_resp_header(conn, "mcp-protocol-version", version)
  end
end
