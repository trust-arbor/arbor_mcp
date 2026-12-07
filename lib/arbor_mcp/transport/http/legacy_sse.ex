defmodule Arbor.MCP.Transport.HTTP.LegacySSE do
  @moduledoc """
  Client transport for the deprecated MCP 2024-11-05 HTTP+SSE protocol.

  This is **not** Streamable HTTP. `transport: :http, use_sse: true` GETs the
  same MCP endpoint after `initialize`. This transport instead:

  1. GETs `{base}/sse` (or `:sse_path`) with `Accept: text/event-stream`
  2. Reads the first `endpoint` event (POST URI + `sessionId`)
  3. POSTs JSON-RPC to that advertised URI, which must be on the origin of
     `:url` (same scheme, host and port). Unless `:post_path` is set,
     `connect/1` fails with `:endpoint_origin_mismatch` for any other,
     because requests and the configured headers would go to a host the
     caller did not name
  4. Receives responses and server requests on the GET SSE stream

  ## Options

  - `:url` - server origin or mount prefix, e.g. `"http://localhost:4000"`
  - `:sse_path` - GET path (default `"/sse"`)
  - `:post_path` - optional override of the advertised POST path; the query
    of the `endpoint` event, `sessionId` included, is preserved. The POST then
    goes to this path on the origin of `:url` (not under a path prefix of
    `:url`), whatever origin the server advertised
  - `:headers` - extra HTTP headers
  - `:timeout` / `:request_timeout` / `:stream_handshake_timeout`
  - `:security` - only `:tls` is used: TLS settings for HTTPS, built as for
    `transport: :http` (see `Arbor.MCP.Transport.HTTP.build_ssl_options/1`).
    Without it, peers are verified against the default trust store.

  ## Example

      {:ok, client} =
        Arbor.MCP.Client.start_link(
          transport: :sse,
          url: "http://localhost:4000"
        )
  """

  @behaviour Arbor.MCP.Transport

  require Logger

  alias Arbor.MCP.Client.{Deadline, Lifetime}
  alias Arbor.MCP.Internal.{CACerts, DNSResolver, Options, Security}
  alias Arbor.MCP.Transport.HTTP
  alias Arbor.MCP.Transport.HTTP.{BoundedClient, TargetPolicy}
  alias Arbor.MCP.Transport.SSEClient
  alias Arbor.RPC.LogSummary

  defstruct [
    :base_url,
    :deadline,
    :sse_url,
    :post_url,
    :session_id,
    :sse_pid,
    :headers,
    :timeouts,
    :max_response_bytes,
    :max_stream_buffer_bytes,
    :max_request_bytes,
    :dns_timeout_ms,
    :dns_resolver,
    :allowed_private_hosts,
    :security
  ]

  @type t :: %__MODULE__{
          base_url: String.t(),
          sse_url: String.t(),
          post_url: String.t(),
          session_id: String.t(),
          sse_pid: pid(),
          headers: [{String.t(), String.t()}],
          timeouts: map(),
          max_response_bytes: pos_integer(),
          max_stream_buffer_bytes: pos_integer(),
          max_request_bytes: pos_integer(),
          dns_timeout_ms: pos_integer(),
          dns_resolver: module() | function(),
          allowed_private_hosts: [String.t()],
          security: map() | nil
        }

  @default_sse_path "/sse"
  @default_max_response_bytes 8 * 1_024 * 1_024
  @default_max_stream_buffer_bytes 1 * 1_024 * 1_024
  @default_max_request_bytes 8 * 1_024 * 1_024

  @impl true
  def connect(opts) do
    raw_url = Keyword.fetch!(opts, :url)
    sse_path = normalize_path(path_opt(opts, :sse_path, :legacy_http_sse_path, @default_sse_path))
    post_path = optional_path(path_opt(opts, :post_path, :legacy_http_sse_post_path, nil))
    headers = Keyword.get(opts, :headers, [])

    timeouts = %{
      connect: Keyword.get(opts, :timeout, 5_000),
      request: Keyword.get(opts, :request_timeout, 30_000),
      stream_handshake: Keyword.get(opts, :stream_handshake_timeout, 15_000),
      stream_idle: Keyword.get(opts, :stream_idle_timeout, 60_000)
    }

    max_response_bytes =
      Options.positive_integer(opts, :max_response_bytes, @default_max_response_bytes)

    max_stream_buffer_bytes =
      Options.positive_integer(opts, :max_stream_buffer_bytes, @default_max_stream_buffer_bytes)

    max_request_bytes =
      Options.positive_integer(opts, :max_request_bytes, @default_max_request_bytes)

    dns_timeout_ms = Options.positive_integer(opts, :dns_timeout_ms, 1_000)
    dns_resolver = Keyword.get(opts, :dns_resolver, DNSResolver)
    allowed_private_hosts = Keyword.get(opts, :allowed_private_hosts, [])
    security = Keyword.get(opts, :security)

    base_url = origin(raw_url)
    sse_url = join_url(raw_url, sse_path)

    network_opts = [
      dns_timeout_ms: dns_timeout_ms,
      dns_resolver: dns_resolver,
      allowed_private_hosts: allowed_private_hosts
    ]

    with :ok <- validate_security(security),
         :ok <- TargetPolicy.validate_options(network_opts),
         {:ok, ssl_opts} <- transport_opts(sse_url, security),
         {:ok, sse_pid} <-
           start_sse(
             sse_url,
             headers,
             timeouts,
             max_response_bytes,
             max_stream_buffer_bytes,
             network_opts,
             ssl_opts
           ),
         {:ok, advertised_url, session_id} <-
           await_endpoint(sse_pid, timeouts.stream_handshake, base_url),
         {:ok, post_url} <- post_url(advertised_url, post_path, base_url, sse_pid) do
      Logger.debug("Legacy HTTP+SSE connected",
        endpoint_hash: LogSummary.fingerprint(sse_url),
        session_id_hash: LogSummary.fingerprint(session_id)
      )

      :telemetry.execute([:arbor_mcp, :transport, :connection, :opened], %{}, %{
        transport: :sse,
        endpoint_hash: LogSummary.fingerprint(sse_url)
      })

      {:ok,
       %__MODULE__{
         base_url: base_url,
         sse_url: sse_url,
         post_url: post_url,
         session_id: session_id,
         sse_pid: sse_pid,
         headers: headers,
         timeouts: timeouts,
         max_response_bytes: max_response_bytes,
         max_stream_buffer_bytes: max_stream_buffer_bytes,
         max_request_bytes: max_request_bytes,
         dns_timeout_ms: dns_timeout_ms,
         dns_resolver: dns_resolver,
         allowed_private_hosts: allowed_private_hosts,
         security: security
       }}
    else
      {:error, reason} = error ->
        Logger.debug("Legacy HTTP+SSE connect failed", reason: LogSummary.describe(reason))
        error
    end
  end

  # The request's own deadline decides how long its POST may wait; the
  # client caps it at :request_timeout unless progress keeps it alive.
  defp response_timeout(%{deadline: deadline}) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp response_timeout(state), do: state.timeouts.request

  @impl true
  def send_message(message, %__MODULE__{} = state) do
    body = encode_body(message)

    headers =
      [
        {"content-type", "application/json"},
        {"accept", "application/json"}
        | state.headers
      ]
      |> Enum.uniq_by(fn {name, _} -> String.downcase(to_string(name)) end)

    result =
      with {:ok, transport_opts} <- transport_opts(state.post_url, state.security) do
        BoundedClient.request(:post, state.post_url, headers, "application/json", body,
          auth_headers_only: true,
          connect_timeout: state.timeouts.connect,
          request_timeout: response_timeout(state),
          max_request_bytes: state.max_request_bytes,
          max_response_bytes: state.max_response_bytes,
          transport_opts: transport_opts,
          dns_timeout_ms: state.dns_timeout_ms,
          dns_resolver: state.dns_resolver,
          allowed_private_hosts: state.allowed_private_hosts,
          deadline: state.deadline
        )
      end

    case result do
      {:ok, {{_, status, _}, _headers, _body}} when status in [200, 202, 204] ->
        {:ok, state}

      {:ok, {{_, status, _}, _headers, body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def receive_message(%__MODULE__{} = state), do: receive_message(state, :infinity)

  @doc false
  def receive_message(%__MODULE__{sse_pid: sse_pid} = state, timeout) when is_pid(sse_pid) do
    send(sse_pid, {:change_parent, self()})

    deadline =
      case timeout do
        :infinity -> :infinity
        n when is_integer(n) and n >= 0 -> System.monotonic_time(:millisecond) + n
      end

    do_receive(state, deadline)
  end

  @impl true
  def close(%__MODULE__{sse_pid: sse_pid} = state) do
    :telemetry.execute([:arbor_mcp, :transport, :connection, :closed], %{}, %{
      transport: :sse,
      session_id_hash: if(state.session_id, do: LogSummary.fingerprint(state.session_id))
    })

    Lifetime.native_stop(
      sse_pid,
      SSEClient,
      fn timeout -> GenServer.stop(sse_pid, :normal, timeout) end,
      state.deadline || Deadline.after_ms(1_000)
    )
  end

  @impl true
  def connected?(%__MODULE__{sse_pid: sse_pid}) when is_pid(sse_pid), do: Process.alive?(sse_pid)
  def connected?(_state), do: false

  @impl true
  def linked_processes(%__MODULE__{sse_pid: sse_pid}) when is_pid(sse_pid), do: [sse_pid]
  def linked_processes(_state), do: []

  defp start_sse(
         url,
         headers,
         timeouts,
         max_response_bytes,
         max_buffer_bytes,
         network_opts,
         ssl_opts
       ) do
    opts = [
      url: url,
      headers: headers,
      parent: self(),
      reconnect: false,
      connect_timeout: timeouts.connect,
      handshake_timeout: timeouts.stream_handshake,
      idle_timeout: timeouts.stream_idle,
      max_response_bytes: max_response_bytes,
      max_buffer_bytes: max_buffer_bytes,
      dns_timeout_ms: network_opts[:dns_timeout_ms],
      dns_resolver: network_opts[:dns_resolver],
      allowed_private_hosts: network_opts[:allowed_private_hosts],
      ssl_opts: ssl_opts
    ]

    case SSEClient.start_link(opts) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_security(nil), do: :ok
  defp validate_security(security), do: Security.validate_config(security)

  # TLS options for one request, built like the HTTP transport's. A trust store
  # that cannot be loaded fails the request instead of raising.
  defp transport_opts(url, security) do
    case URI.parse(url).scheme do
      "https" ->
        try do
          {:ok, HTTP.build_ssl_options(tls_config(security))}
        rescue
          e in CACerts.UnavailableError -> {:error, {:trust_store_unavailable, e.reason}}
        end

      _other ->
        {:ok, []}
    end
  end

  defp tls_config(%{tls: tls}) when is_map(tls), do: tls
  defp tls_config(_security), do: %{}

  defp await_endpoint(sse_pid, timeout, base_url) do
    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      do_await_endpoint(sse_pid, deadline, base_url)
    catch
      :error, reason ->
        endpoint_failure(sse_pid, reason)
    else
      {:ok, _, _} = ok ->
        ok

      {:error, reason} ->
        endpoint_failure(sse_pid, reason)
    end
  end

  defp do_await_endpoint(sse_pid, deadline, base_url) do
    receive do
      {:client_lifetime_event, epoch, event}
      when is_tuple(event) and tuple_size(event) >= 2 and elem(event, 1) == sse_pid ->
        if Lifetime.event?(epoch),
          do: endpoint_message(event, sse_pid, deadline, base_url),
          else: do_await_endpoint(sse_pid, deadline, base_url)

      event when is_tuple(event) and tuple_size(event) >= 2 and elem(event, 1) == sse_pid ->
        endpoint_message(event, sse_pid, deadline, base_url)
    after
      remaining(deadline) -> {:error, :endpoint_timeout}
    end
  end

  defp endpoint_message({:sse_connected, _pid}, pid, deadline, base_url),
    do: do_await_endpoint(pid, deadline, base_url)

  defp endpoint_message({:sse_event, _pid, event}, pid, deadline, base_url) do
    send(pid, {:sse_event_ack, self()})

    if endpoint_event?(event),
      do: parse_endpoint_event(event.data, base_url),
      else: do_await_endpoint(pid, deadline, base_url)
  end

  defp endpoint_message({:sse_error, _source, reason}, _pid, _deadline, _base_url),
    do: {:error, {:sse_error, reason}}

  defp endpoint_message({:sse_closed, _pid}, _pid2, _deadline, _base_url),
    do: {:error, :connection_closed}

  defp endpoint_message({:sse_not_supported, _pid}, _pid2, _deadline, _base_url),
    do: {:error, :sse_not_supported}

  defp endpoint_message(_other, pid, deadline, base_url),
    do: do_await_endpoint(pid, deadline, base_url)

  defp do_receive(state, deadline) do
    receive do
      {:client_lifetime_event, epoch, event}
      when is_tuple(event) and tuple_size(event) >= 2 and elem(event, 1) == state.sse_pid ->
        if Lifetime.event?(epoch),
          do: receive_event(event, state, deadline),
          else: do_receive(state, deadline)

      event when is_tuple(event) and tuple_size(event) >= 2 and elem(event, 1) == state.sse_pid ->
        receive_event(event, state, deadline)
    after
      remaining(deadline) -> {:error, :timeout}
    end
  end

  defp receive_event({:sse_event, pid, event}, state, deadline) do
    send(pid, {:sse_event_ack, self()})
    handle_sse_event(event, state, deadline)
  end

  defp receive_event({:sse_error, _pid, reason}, _state, _deadline),
    do: {:error, {:sse_error, reason}}

  defp receive_event({:sse_closed, _pid}, _state, _deadline), do: {:error, :closed}

  defp receive_event({:sse_not_supported, _pid}, _state, _deadline),
    do: {:error, :sse_not_supported}

  defp receive_event(_other, state, deadline), do: do_receive(state, deadline)

  defp handle_sse_event(event, state, deadline) do
    cond do
      endpoint_event?(event) ->
        do_receive(state, deadline)

      skip_event?(event) ->
        do_receive(state, deadline)

      true ->
        decode_message_event(event.data, state, deadline)
    end
  end

  defp decode_message_event(data, state, deadline) do
    case Jason.decode(data) do
      {:ok, %{"type" => "keep-alive"}} ->
        do_receive(state, deadline)

      {:ok, message} ->
        {:ok, message, state}

      {:error, reason} ->
        {:error, {:json_decode_error, reason}}
    end
  end

  defp endpoint_event?(%{type: type}) when type in ["endpoint"], do: true
  defp endpoint_event?(_event), do: false

  defp skip_event?(%{type: type}) when type in ["heartbeat", "connected"], do: true
  defp skip_event?(%{data: data}) when data in [nil, ""], do: true
  defp skip_event?(_event), do: false

  defp parse_endpoint_event(data, base_url) when is_binary(data) do
    data = String.trim(data)

    with {:ok, uri} <- parse_uri(data, base_url),
         {:ok, session_id} <- session_id_from_uri(uri) do
      {:ok, URI.to_string(uri), session_id}
    end
  end

  defp parse_endpoint_event(_data, _base_url), do: {:error, :invalid_endpoint_event}

  defp parse_uri(data, base_url) do
    uri = URI.parse(data)

    cond do
      uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" ->
        {:ok, uri}

      # A path is appended to the origin as it is. Resolving it as a
      # reference would let `/http://other/` or `//other/` name another host.
      String.starts_with?(data, "/") ->
        {:ok, URI.parse(base_url <> data)}

      true ->
        {:error, :invalid_endpoint_event}
    end
  end

  defp session_id_from_uri(%URI{query: query}) when is_binary(query) do
    case Map.get(URI.decode_query(query), "sessionId") do
      session_id when is_binary(session_id) and session_id != "" -> {:ok, session_id}
      _missing -> {:error, :missing_session_id}
    end
  end

  defp session_id_from_uri(_uri), do: {:error, :missing_session_id}

  # The POST URL comes from the server, so it must stay on the origin the
  # caller configured: every request, with the caller's headers, goes there.
  # A server that names another origin is refused and its stream is closed.
  # With :post_path the URL is rebuilt on the configured origin and only the
  # advertised query is kept, so the advertised origin does not matter.
  defp post_url(advertised_url, post_path, base_url, sse_pid) do
    case checked_post_url(advertised_url, post_path, base_url) do
      {:ok, _post_url} = ok -> ok
      {:error, reason} -> endpoint_failure(sse_pid, reason)
    end
  end

  defp checked_post_url(advertised_url, nil, base_url) do
    if same_origin?(advertised_url, base_url),
      do: {:ok, advertised_url},
      else: {:error, :endpoint_origin_mismatch}
  end

  defp checked_post_url(advertised_url, post_path, base_url) do
    advertised = URI.parse(advertised_url)
    override = URI.parse(join_url(base_url, post_path))

    {:ok, override |> Map.put(:query, advertised.query) |> URI.to_string()}
  end

  @doc false
  # The POST URL and session id for an `endpoint` event's data, as connect/1
  # decides them for a client configured with `url` and `post_path`.
  @spec endpoint_post_url(String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  def endpoint_post_url(data, url, post_path) do
    base_url = origin(url)

    with {:ok, advertised_url, session_id} <- parse_endpoint_event(data, base_url),
         {:ok, post_url} <- checked_post_url(advertised_url, post_path, base_url) do
      {:ok, post_url, session_id}
    end
  end

  @doc false
  # Whether two HTTP(S) URLs have the same scheme, host and effective port.
  # A string that names no origin is the same origin as nothing.
  @spec same_origin?(String.t(), String.t()) :: boolean()
  def same_origin?(url, other) do
    case {origin_key(url), origin_key(other)} do
      {{:ok, key}, {:ok, key}} -> true
      _different -> false
    end
  end

  defp origin_key(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and is_integer(port) ->
        {:ok, {scheme, String.downcase(host, :ascii), port}}

      _other ->
        :error
    end
  end

  defp encode_body(message) when is_binary(message), do: message
  defp encode_body(message), do: Jason.encode!(message)

  defp path_opt(opts, primary, alias_key, default) do
    Keyword.get(opts, primary, Keyword.get(opts, alias_key, default))
  end

  defp optional_path(nil), do: nil
  defp optional_path(path), do: normalize_path(path)

  defp normalize_path("/" <> _rest = path), do: path
  defp normalize_path(path) when is_binary(path), do: "/" <> path

  defp origin(url) do
    uri = URI.parse(url)
    "#{uri.scheme}://#{bracketed(uri.host)}#{port_suffix(uri)}"
  end

  # URI.parse/1 takes the brackets off an IPv6 literal; a URL needs them.
  defp bracketed(host) when is_binary(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  defp bracketed(host), do: host

  defp port_suffix(%URI{scheme: "http", port: port}) when port in [80, nil], do: ""
  defp port_suffix(%URI{scheme: "https", port: port}) when port in [443, nil], do: ""
  defp port_suffix(%URI{port: nil}), do: ""
  defp port_suffix(%URI{port: port}), do: ":#{port}"

  defp join_url(base, path) do
    uri = URI.parse(base)
    prefix = uri.path || ""

    joined =
      case {String.trim_trailing(prefix, "/"), String.trim_leading(path, "/")} do
        {"", rest} -> "/" <> rest
        {mount, rest} -> mount <> "/" <> rest
      end

    URI.to_string(%{uri | path: joined, query: nil, fragment: nil})
  end

  defp remaining(:infinity), do: :infinity

  defp remaining(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  # The stream is unlinked first: one that is waiting for an event to be
  # acknowledged cannot be stopped in time and is killed, and that must not
  # reach the caller. What it had already sent here is dropped with it.
  defp endpoint_failure(pid, reason) do
    Process.unlink(pid)

    cleanup =
      Lifetime.native_stop(
        pid,
        SSEClient,
        fn timeout -> GenServer.stop(pid, :normal, timeout) end,
        Deadline.after_ms(1_000)
      )

    drop_stream_messages(pid)

    case cleanup do
      :ok -> {:error, reason}
      {:error, _} -> {:error, {:cleanup_failed, reason, cleanup}}
    end
  end

  defp drop_stream_messages(pid) do
    receive do
      {:EXIT, ^pid, _reason} ->
        drop_stream_messages(pid)

      {:client_lifetime_event, _epoch, event}
      when is_tuple(event) and tuple_size(event) >= 2 and elem(event, 1) == pid ->
        drop_stream_messages(pid)

      {tag, ^pid} when tag in [:sse_connected, :sse_closed, :sse_not_supported] ->
        drop_stream_messages(pid)

      {tag, ^pid, _payload} when tag in [:sse_event, :sse_error] ->
        drop_stream_messages(pid)
    after
      0 -> :ok
    end
  end
end

defimpl Inspect, for: Arbor.MCP.Transport.HTTP.LegacySSE do
  # Header values, the session id and the session query never print; see
  # Arbor.MCP.Internal.Redaction.
  def inspect(state, opts),
    do: Inspect.Any.inspect(Arbor.MCP.Internal.Redaction.legacy_sse(state), opts)
end
