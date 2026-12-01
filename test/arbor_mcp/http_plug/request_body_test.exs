defmodule Arbor.MCP.HttpPlug.RequestBodyTest do
  @moduledoc """
  A request body that the plug does not read in full is answered and, over
  HTTP/1.x, the connection is closed (RFC 9110, section 15.5.14): the unread
  rest stays on the connection, and the next request on it, possibly another
  client's behind a proxy, must not start inside that rest. A body that was
  read in full, by the adapter or by an upstream plug, leaves nothing on the
  connection, which then stays open. HTTP/2 forbids the `connection` header
  (RFC 9113, section 8.2.2); there the answer ends the stream.
  """

  use ExUnit.Case, async: true

  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Test.RuntimeHTTPFixture

  @body_limit 1_000

  # Well below the 15 s for which Bandit would otherwise wait for the rest of
  # the body before it serves the next request or closes the connection.
  @deadline 5_000

  # The Plug test adapter, except that reading the request body fails.
  defmodule UnreadableBodyAdapter do
    @moduledoc false
    @behaviour Plug.Conn.Adapter

    alias Plug.Adapters.Test.Conn, as: TestAdapter

    @impl true
    def read_req_body(_payload, _opts), do: {:error, :timeout}

    @impl true
    defdelegate send_resp(payload, status, headers, body), to: TestAdapter

    @impl true
    defdelegate send_file(payload, status, headers, path, offset, length), to: TestAdapter

    @impl true
    defdelegate send_chunked(payload, status, headers), to: TestAdapter

    @impl true
    defdelegate chunk(payload, body), to: TestAdapter

    @impl true
    defdelegate inform(payload, status, headers), to: TestAdapter

    @impl true
    defdelegate upgrade(payload, protocol, opts), to: TestAdapter

    @impl true
    defdelegate push(payload, path, headers), to: TestAdapter

    @impl true
    defdelegate get_peer_data(payload), to: TestAdapter

    @impl true
    defdelegate get_sock_data(payload), to: TestAdapter

    @impl true
    defdelegate get_ssl_data(payload), to: TestAdapter

    @impl true
    defdelegate get_http_protocol(payload), to: TestAdapter
  end

  setup do
    runtime = RuntimeHTTPFixture.start()
    opts = HttpPlug.init(runtime: runtime, path: "/mcp", body_limit: @body_limit)
    %{runtime: runtime, opts: opts}
  end

  test "over HTTP/1.1 a too large body gets 413 and the connection closes at once", %{
    runtime: runtime
  } do
    port = start_listener(runtime)
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    # The body announces far more than the limit; only part of it arrives.
    :ok =
      :gen_tcp.send(socket, [
        "POST /mcp HTTP/1.1\r\n",
        "host: 127.0.0.1\r\n",
        "content-type: application/json\r\n",
        "accept: application/json, text/event-stream\r\n",
        "content-length: 1000000\r\n\r\n",
        :binary.copy("x", 2 * @body_limit)
      ])

    started = System.monotonic_time(:millisecond)
    assert {:closed, response} = read_until_closed(socket, started + @deadline, "")

    assert response =~ ~r/\AHTTP\/1\.1 413 /
    assert response =~ ~r/\r\nconnection: close\r\n/i
    assert response =~ "Request body too large"
  end

  test "over HTTP/2 a too large body gets 413 without a connection header", %{
    runtime: runtime
  } do
    port = start_listener(runtime)
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http2])
    assert Mint.HTTP.protocol(conn) == :http2

    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json, text/event-stream"},
      {"content-length", "1000000"}
    ]

    {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", "/mcp", headers, :stream)
    {:ok, conn} = Mint.HTTP.stream_request_body(conn, ref, :binary.copy("x", 2 * @body_limit))

    response = collect_h2(conn, ref, %{status: nil, headers: [], body: ""})

    assert response.status == 413
    refute List.keymember?(response.headers, "connection", 0)
    assert response.body == "Request body too large"
  end

  test "a body the adapter returns whole but past the limit gets 413 and keeps the connection",
       %{opts: opts} do
    conn =
      Plug.Test.conn(:post, "/mcp", :binary.copy("x", @body_limit + 1))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> HttpPlug.call(opts)

    assert conn.status == 413
    assert conn.resp_body == "Request body too large"
    assert Plug.Conn.get_resp_header(conn, "connection") == []
  end

  test "an unreadable body gets 400 and closes the connection", %{opts: opts} do
    conn =
      Plug.Test.conn(:post, "/mcp", "{}")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> then(fn %Plug.Conn{adapter: {_adapter, payload}} = conn ->
        %{conn | adapter: {UnreadableBodyAdapter, payload}}
      end)
      |> HttpPlug.call(opts)

    assert conn.status == 400
    assert conn.resp_body == "Invalid request body"
    assert Plug.Conn.get_resp_header(conn, "connection") == ["close"]
  end

  test "a too large body read by an upstream plug gets 413 and keeps the connection", %{
    opts: opts
  } do
    conn =
      Plug.Test.conn(:post, "/mcp", "")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.assign(:raw_body, :binary.copy("x", @body_limit + 1))
      |> HttpPlug.call(opts)

    assert conn.status == 413
    assert conn.resp_body == "Request body too large"
    assert Plug.Conn.get_resp_header(conn, "connection") == []
  end

  test "a too large parsed body gets 413 and keeps the connection", %{opts: opts} do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "ping",
      "params" => %{"padding" => :binary.copy("x", @body_limit)}
    }

    # As after Plug.Parsers: the body is read, and only `body_params` holds it.
    conn =
      Plug.Test.conn(:post, "/mcp", "")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Map.merge(%{body_params: request, params: request})
      |> HttpPlug.call(opts)

    assert conn.status == 413
    assert conn.resp_body == "Request body too large"
    assert Plug.Conn.get_resp_header(conn, "connection") == []
  end

  defp start_listener(runtime) do
    listener =
      start_supervised!(
        {Bandit,
         plug: {HttpPlug, runtime: runtime, path: "/mcp", body_limit: @body_limit},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    port
  end

  defp read_until_closed(socket, deadline, received) do
    remaining = deadline - System.monotonic_time(:millisecond)

    case :gen_tcp.recv(socket, 0, max(remaining, 0)) do
      {:ok, data} -> read_until_closed(socket, deadline, received <> data)
      {:error, :closed} -> {:closed, received}
      {:error, reason} -> {reason, received}
    end
  end

  defp collect_h2(conn, ref, response) do
    receive do
      message ->
        {:ok, conn, events} = Mint.HTTP.stream(conn, message)

        response =
          Enum.reduce(events, response, fn
            {:status, ^ref, status}, acc -> %{acc | status: status}
            {:headers, ^ref, headers}, acc -> %{acc | headers: acc.headers ++ headers}
            {:data, ^ref, data}, acc -> %{acc | body: acc.body <> data}
            {:done, ^ref}, acc -> Map.put(acc, :done, true)
            {:error, ^ref, reason}, _acc -> flunk("HTTP/2 stream failed: #{inspect(reason)}")
            _other, acc -> acc
          end)

        if Map.get(response, :done) do
          Mint.HTTP.close(conn)
          response
        else
          collect_h2(conn, ref, response)
        end
    after
      @deadline -> flunk("no complete response: #{inspect(response)}")
    end
  end
end
