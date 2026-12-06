defmodule Arbor.MCP.HttpPlug.RequestBodyTest do
  @moduledoc """
  A request body that the plug does not read in full is answered and, over
  HTTP/1.x, the connection is closed (RFC 9110, section 15.5.14): the unread
  rest stays on the connection, and the next request on it, possibly another
  client's behind a proxy, must not start inside that rest. A body that was
  read in full, by the adapter or by an upstream plug, leaves nothing on the
  connection, which then stays open. HTTP/2 forbids the `connection` header
  (RFC 9113, section 8.2.2); there the answer ends the stream.

  A read that stops short of the limit is a timeout (408), not a too large
  body: Bandit's HTTP/2 returns what it has when the read times out. A read
  waits `:body_read_timeout_ms` for more of the body, and never past the
  request's own deadline.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Server.HTTP.Config
  alias Arbor.MCP.Test.RuntimeHTTPFixture

  @body_limit 1_000

  # Well below the 15 s for which Bandit would otherwise wait for the rest of
  # the body before it serves the next request or closes the connection.
  @deadline 5_000

  # The Plug test adapter, except that reading the request body gives the
  # result the test put in the payload under `:scripted_read`.
  defmodule ScriptedBodyAdapter do
    @moduledoc false
    @behaviour Plug.Conn.Adapter

    alias Plug.Adapters.Test.Conn, as: TestAdapter

    @impl true
    def read_req_body(%{scripted_read: result} = payload, opts) do
      send(self(), {:read_opts, opts})

      case result do
        {:error, reason} -> {:error, reason}
        {:more, data} -> {:more, data, payload}
      end
    end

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

  # Bandit drops a `connection` header from an HTTP/2 response itself, so
  # this cannot show that the plug leaves it out; the protocol tests below do.
  test "over HTTP/2 a too large body gets 413 on its stream", %{runtime: runtime} do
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

  for protocol <- [:"HTTP/1", :"HTTP/1.0", :"HTTP/1.1"] do
    test "over #{protocol} an unread rest closes the connection", %{opts: opts} do
      conn = call_with_protocol(unquote(protocol), :binary.copy("x", @body_limit + 2), opts)

      assert conn.status == 413
      assert Plug.Conn.get_resp_header(conn, "connection") == ["close"]
    end
  end

  test "over HTTP/2 an unread rest sets no connection header", %{opts: opts} do
    conn = call_with_protocol(:"HTTP/2", :binary.copy("x", @body_limit + 2), opts)

    assert conn.status == 413
    assert conn.resp_body == "Request body too large"
    assert Plug.Conn.get_resp_header(conn, "connection") == []
  end

  test "a read that stops short of the limit gets 408 and closes the connection", %{
    opts: opts
  } do
    conn = call_with_read({:more, ~s({"json)}, opts)

    assert conn.status == 408
    assert conn.resp_body == "Request timeout"
    assert Plug.Conn.get_resp_header(conn, "connection") == ["close"]
  end

  test "a read that stops with exactly the limit gets 408", %{opts: opts} do
    conn = call_with_read({:more, :binary.copy("x", @body_limit)}, opts)

    assert conn.status == 408
  end

  test "a read that stops past the limit gets 413 and closes the connection", %{opts: opts} do
    conn = call_with_read({:more, :binary.copy("x", @body_limit + 1)}, opts)

    assert conn.status == 413
    assert Plug.Conn.get_resp_header(conn, "connection") == ["close"]
  end

  test "a body read that times out gets 408 and closes the connection", %{opts: opts} do
    {conn, log} = with_log(fn -> call_with_read({:error, :timeout}, opts) end)

    assert conn.status == 408
    assert conn.resp_body == "Request timeout"
    assert Plug.Conn.get_resp_header(conn, "connection") == ["close"]
    assert log =~ "Failed to read MCP request body"
  end

  test "an unreadable body gets 400 and closes the connection", %{opts: opts} do
    {conn, log} = with_log(fn -> call_with_read({:error, :protocol_error}, opts) end)

    assert conn.status == 400
    assert conn.resp_body == "Invalid request body"
    assert Plug.Conn.get_resp_header(conn, "connection") == ["close"]
    assert log =~ "Failed to read MCP request body"
  end

  describe ":body_read_timeout_ms" do
    test "is 15 s by default", %{opts: opts} do
      with_log(fn -> call_with_read({:error, :timeout}, opts) end)

      assert_received {:read_opts, read_opts}
      assert read_opts[:read_timeout] == 15_000
    end

    test "bounds how long a read waits", %{runtime: runtime} do
      opts = init(runtime, body_read_timeout_ms: 200)
      with_log(fn -> call_with_read({:error, :timeout}, opts) end)

      assert_received {:read_opts, read_opts}
      assert read_opts[:read_timeout] == 200
    end

    test "ends a second before the request's deadline" do
      runtime =
        RuntimeHTTPFixture.start(RuntimeHTTPFixture.EmptyHandler, request_timeout_ms: 5_000)

      opts = init(runtime, body_read_timeout_ms: 10_000)
      with_log(fn -> call_with_read({:error, :timeout}, opts) end)

      assert_received {:read_opts, read_opts}
      assert read_opts[:read_timeout] in 1..4_000
    end

    test "keeps a quarter of a short time left" do
      runtime =
        RuntimeHTTPFixture.start(RuntimeHTTPFixture.EmptyHandler, request_timeout_ms: 1_200)

      opts = init(runtime, [])
      with_log(fn -> call_with_read({:error, :timeout}, opts) end)

      # Three quarters of at most 1_200 ms, and no cliff near one second.
      assert_received {:read_opts, read_opts}
      assert read_opts[:read_timeout] in 300..900
    end

    # Under a second left there was once no reserve at all, and so no 408.
    test "keeps a quarter of less than a second left" do
      runtime =
        RuntimeHTTPFixture.start(RuntimeHTTPFixture.EmptyHandler, request_timeout_ms: 800)

      opts = init(runtime, [])
      with_log(fn -> call_with_read({:error, :timeout}, opts) end)

      assert_received {:read_opts, read_opts}
      assert read_opts[:read_timeout] in 200..600
    end

    test ":infinity leaves the request's deadline, less that second, as the only bound" do
      runtime =
        RuntimeHTTPFixture.start(RuntimeHTTPFixture.EmptyHandler, request_timeout_ms: 20_000)

      opts = init(runtime, body_read_timeout_ms: :infinity)
      with_log(fn -> call_with_read({:error, :timeout}, opts) end)

      assert_received {:read_opts, read_opts}
      assert read_opts[:read_timeout] in 15_001..19_000
    end

    test "must be a positive integer or :infinity", %{runtime: runtime, opts: opts} do
      for invalid <- [0, -1, 1.5, "15", nil] do
        assert_raise ArgumentError, ~r/:body_read_timeout_ms must be a positive integer/, fn ->
          init(runtime, body_read_timeout_ms: invalid)
        end

        # An options map that did not come from init/1 is checked as well.
        assert_raise ArgumentError, ~r/:body_read_timeout_ms must be a positive integer/, fn ->
          call_with_read({:error, :timeout}, %{opts | body_read_timeout_ms: invalid})
        end

        # An owned listener refuses it before anything is started.
        assert {:error, {:invalid_http_option, :body_read_timeout_ms}} =
                 Config.new(
                   [transport: :http, http_adapter: :bandit, body_read_timeout_ms: invalid],
                   :owned
                 )
      end
    end

    test "reaches the mount from owned and borrowed server configuration" do
      for ownership <- [:owned, :borrowed] do
        assert {:ok, %{plug_options: plug}} =
                 Config.new(
                   [transport: :http, http_adapter: :bandit, body_read_timeout_ms: 40],
                   ownership
                 )

        assert plug[:body_read_timeout_ms] == 40
      end
    end

    # The tests from here on are about time itself: they wait out a timeout,
    # or pause for longer than one.
    test "over HTTP/2 a body that stops arriving gets 408", %{runtime: runtime} do
      port = start_listener(runtime, body_read_timeout_ms: 200)
      {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http2])

      headers = [
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"content-length", "20"}
      ]

      {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", "/mcp", headers, :stream)
      {:ok, conn} = Mint.HTTP.stream_request_body(conn, ref, ~s({"json))

      response = collect_h2(conn, ref, %{status: nil, headers: [], body: ""})

      assert response.status == 408
      assert response.body == "Request timeout"
    end

    test "over HTTP/1.1 a body that stops arriving gets Bandit's 408 and the connection closes",
         %{runtime: runtime} do
      port = start_listener(runtime, body_read_timeout_ms: 200)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, [post_head(20), ~s({"json)])

      {result, _log} =
        with_log(fn ->
          read_until_closed(socket, System.monotonic_time(:millisecond) + @deadline, "")
        end)

      assert {:closed, response} = result
      assert response =~ ~r/\AHTTP\/1\.1 408 /
    end

    # The request's deadline is nearer than the read timeout: the read gives
    # up before it, while the 408 can still be sent.
    test "over HTTP/2 a body that stops arriving gets 408 before a nearer request deadline" do
      runtime =
        RuntimeHTTPFixture.start(RuntimeHTTPFixture.EmptyHandler, request_timeout_ms: 1_500)

      port = start_listener(runtime)
      {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http2])

      headers = [
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"content-length", "20"}
      ]

      {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", "/mcp", headers, :stream)
      {:ok, conn} = Mint.HTTP.stream_request_body(conn, ref, ~s({"json))

      response = collect_h2(conn, ref, %{status: nil, headers: [], body: ""})

      assert response.status == 408
    end

    # Bandit's HTTP/1 waits the timeout for each 64 KiB piece, not for the
    # body: this one takes longer than the timeout and never pauses that long.
    test "over HTTP/1.1 a body that keeps arriving may take longer than the timeout",
         %{runtime: runtime} do
      port = start_listener(runtime, body_read_timeout_ms: 1_500, body_limit: 300_000)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      piece = :binary.copy("x", 65_536)

      # 1_800 ms in all. Each send is one 64 KiB piece, so whatever part of
      # the first one Bandit read with the head, every read of a piece is
      # completed by the next send, after one 600 ms pause at most.
      :ok = :gen_tcp.send(socket, [post_head(4 * 65_536), piece])
      Process.sleep(600)
      :ok = :gen_tcp.send(socket, piece)
      Process.sleep(600)
      :ok = :gen_tcp.send(socket, piece)
      Process.sleep(600)
      :ok = :gen_tcp.send(socket, piece)

      # The body is read: it is not JSON, so the answer is the parse error.
      assert read_response(socket) =~ ~r/\AHTTP\/1\.1 400 /
    end
  end

  describe "under Cowboy" do
    setup %{runtime: runtime} do
      %{port: start_cowboy(runtime)}
    end

    # The adapter keeps reading while exactly `:length` bytes have arrived,
    # so a read for one byte past the limit never returned here.
    test "one byte past the limit of a longer body gets 413 and the connection closes at once",
         %{port: port} do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, [post_head(1_000_000), :binary.copy("x", @body_limit + 1)])

      started = System.monotonic_time(:millisecond)
      assert {:closed, response} = read_until_closed(socket, started + @deadline, "")

      assert response =~ ~r/\AHTTP\/1\.1 413 /
      assert response =~ ~r/\r\nconnection: close\r\n/i
    end

    test "a whole body one byte past the limit gets 413 and keeps the connection", %{port: port} do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      body = :binary.copy("x", @body_limit + 1)
      :ok = :gen_tcp.send(socket, [post_head(byte_size(body)), body])

      response = read_response(socket)
      assert response =~ ~r/\AHTTP\/1\.1 413 /
      refute response =~ ~r/\r\nconnection: close\r\n/i

      # The connection serves a second request.
      :ok = :gen_tcp.send(socket, [post_head(byte_size(body)), body])
      assert read_response(socket) =~ ~r/\AHTTP\/1\.1 413 /
    end

    # Plug.Cowboy reads again after each read timeout, and Cowboy answers
    # `100 Continue` to each read while it waits. The read keeps the request's
    # deadline as its timeout, so a client that is slow to start is told once.
    test "a slow client gets one 100 Continue, whatever :body_read_timeout_ms", %{
      runtime: runtime
    } do
      port = start_cowboy(runtime, body_read_timeout_ms: 100)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, [
          "POST /mcp HTTP/1.1\r\n",
          "host: 127.0.0.1\r\n",
          "content-type: application/json\r\n",
          "expect: 100-continue\r\n",
          "content-length: 2\r\n\r\n"
        ])

      # Cowboy is in the read once it has said so. Then five read timeouts.
      first = read_until(socket, ~r/HTTP\/1\.1 100 .*\r\n\r\n/s)
      Process.sleep(500)
      :ok = :gen_tcp.send(socket, "xx")

      received = read_until(socket, ~r/HTTP\/1\.1 400 .*\r\n\r\n/s, first)
      assert length(Regex.scan(~r/HTTP\/1\.1 100 /, received)) == 1
    end

    test "a body of exactly the limit is read", %{port: port} do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      body = :binary.copy("x", @body_limit)
      :ok = :gen_tcp.send(socket, [post_head(byte_size(body)), body])

      # Not JSON, so the plug answers the parse error, not 413.
      assert read_response(socket) =~ ~r/\AHTTP\/1\.1 400 /
    end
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

  defp post_head(content_length) do
    [
      "POST /mcp HTTP/1.1\r\n",
      "host: 127.0.0.1\r\n",
      "content-type: application/json\r\n",
      "accept: application/json, text/event-stream\r\n",
      "content-length: #{content_length}\r\n\r\n"
    ]
  end

  defp call_with_protocol(protocol, body, opts) do
    Plug.Test.conn(:post, "/mcp", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Test.put_http_protocol(protocol)
    |> HttpPlug.call(opts)
  end

  defp call_with_read(result, opts) do
    Plug.Test.conn(:post, "/mcp", "{}")
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> then(fn %Plug.Conn{adapter: {_adapter, payload}} = conn ->
      %{conn | adapter: {ScriptedBodyAdapter, Map.put(payload, :scripted_read, result)}}
    end)
    |> HttpPlug.call(opts)
  end

  defp init(runtime, opts), do: HttpPlug.init(mount(runtime, opts))

  defp mount(runtime, opts),
    do: Keyword.merge([runtime: runtime, path: "/mcp", body_limit: @body_limit], opts)

  defp start_cowboy(runtime, opts \\ []) do
    ref = {__MODULE__, System.unique_integer([:positive])}

    {:ok, _pid} =
      Plug.Cowboy.http(HttpPlug, mount(runtime, opts), ip: {127, 0, 0, 1}, port: 0, ref: ref)

    on_exit(fn ->
      try do
        Plug.Cowboy.shutdown(ref)
      catch
        :exit, _reason -> :ok
      end
    end)

    :ranch.get_port(ref)
  end

  # Everything received until `pattern` matches.
  defp read_until(socket, pattern, received \\ "") do
    if received =~ pattern do
      received
    else
      assert {:ok, data} = :gen_tcp.recv(socket, 0, @deadline)
      read_until(socket, pattern, received <> data)
    end
  end

  defp start_listener(runtime, opts \\ []) do
    listener =
      start_supervised!(
        {Bandit,
         plug: {HttpPlug, mount(runtime, opts)}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    port
  end

  # One whole HTTP/1.1 response: the head, then `content-length` bytes.
  defp read_response(socket, received \\ "") do
    with [head, body] <- String.split(received, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/\r\ncontent-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      received
    else
      _incomplete ->
        assert {:ok, data} = :gen_tcp.recv(socket, 0, @deadline)
        read_response(socket, received <> data)
    end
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
