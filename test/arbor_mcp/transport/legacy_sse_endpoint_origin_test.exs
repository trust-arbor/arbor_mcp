defmodule Arbor.MCP.Transport.LegacySSEEndpointOriginTest do
  # The deprecated HTTP+SSE transport POSTs to the URL of the server's
  # `endpoint` event. That URL has to stay on the origin the caller
  # configured: a server must not be able to send the client's requests and
  # headers to another host.
  use ExUnit.Case, async: true

  alias Arbor.MCP.Client
  alias Arbor.MCP.Transport.HTTP.LegacySSE

  @moduletag :capture_log

  # Serves GET /sse with one `endpoint` event, then holds the stream open
  # until the client closes it or the test ends.
  defp sse_server(endpoint_fun) do
    bypass = Bypass.open()
    test = self()

    Bypass.stub(bypass, "GET", "/sse", fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} =
        Plug.Conn.chunk(conn, "event: endpoint\ndata: #{endpoint_fun.(bypass.port)}\n\n")

      send(test, {:stream_open, self()})

      receive do
        :release -> conn
      after
        5_000 -> conn
      end
    end)

    on_exit(fn -> Bypass.pass(bypass) end)
    bypass
  end

  # A server that fails the test if it receives any request.
  defp untouched_server do
    bypass = Bypass.open()
    test = self()

    Bypass.stub(bypass, "POST", "/messages", fn conn ->
      send(test, {:posted_to_other_origin, conn.request_path})
      Plug.Conn.resp(conn, 202, "")
    end)

    bypass
  end

  defp connect(bypass, opts \\ []) do
    LegacySSE.connect(
      [url: "http://127.0.0.1:#{bypass.port}", stream_handshake_timeout: 2_000] ++ opts
    )
  end

  defp release do
    receive do
      {:stream_open, pid} -> send(pid, :release)
    after
      0 -> :ok
    end
  end

  describe "an absolute endpoint URL" do
    test "on the configured origin is used as it is" do
      server = sse_server(&"http://127.0.0.1:#{&1}/messages?sessionId=s1")

      assert {:ok, %LegacySSE{} = state} = connect(server)
      assert state.post_url == "http://127.0.0.1:#{server.port}/messages?sessionId=s1"
      assert state.session_id == "s1"

      :ok = LegacySSE.close(state)
      release()
    end

    test "on another port is refused, and nothing is sent there" do
      other = untouched_server()
      server = sse_server(fn _port -> "http://127.0.0.1:#{other.port}/messages?sessionId=s1" end)

      assert {:error, :endpoint_origin_mismatch} = connect(server)
      refute_received {:posted_to_other_origin, _path}
      release()
    end

    test "on another host is refused" do
      server = sse_server(&"http://localhost:#{&1}/messages?sessionId=s1")

      assert {:error, :endpoint_origin_mismatch} = connect(server)
      release()
    end

    test "with another scheme is refused" do
      server = sse_server(&"https://127.0.0.1:#{&1}/messages?sessionId=s1")

      assert {:error, :endpoint_origin_mismatch} = connect(server)
      release()
    end

    test "that only names the configured origin as userinfo is refused" do
      other = untouched_server()

      server =
        sse_server(&"http://127.0.0.1:#{&1}@127.0.0.1:#{other.port}/messages?sessionId=s1")

      assert {:error, :endpoint_origin_mismatch} = connect(server)
      refute_received {:posted_to_other_origin, _path}
      release()
    end

    test "on another origin closes the event stream" do
      server = sse_server(fn _port -> "http://127.0.0.1:1/messages?sessionId=s1" end)

      assert {:error, :endpoint_origin_mismatch} = connect(server)
      assert_receive {:stream_open, handler}
      ref = Process.monitor(handler)
      # Cowboy stops the request process when its connection closes.
      assert_receive {:DOWN, ^ref, :process, ^handler, _reason}, 2_000
    end

    test "on another origin is rebuilt on the configured origin by :post_path" do
      other = untouched_server()
      server = sse_server(fn _port -> "http://127.0.0.1:#{other.port}/messages?sessionId=s1" end)

      assert {:ok, %LegacySSE{} = state} = connect(server, post_path: "/inbox")
      assert state.post_url == "http://127.0.0.1:#{server.port}/inbox?sessionId=s1"

      :ok = LegacySSE.close(state)
      release()
    end
  end

  test "a relative endpoint stays on the configured origin" do
    server = sse_server(fn _port -> "/messages?sessionId=s1" end)

    assert {:ok, %LegacySSE{} = state} = connect(server)
    assert state.post_url == "http://127.0.0.1:#{server.port}/messages?sessionId=s1"

    :ok = LegacySSE.close(state)
    release()
  end

  test "a network-path reference stays on the configured origin" do
    other = untouched_server()
    server = sse_server(fn _port -> "//127.0.0.1:#{other.port}/messages?sessionId=s1" end)

    case connect(server) do
      {:ok, %LegacySSE{} = state} ->
        assert URI.parse(state.post_url).port == server.port
        :ok = LegacySSE.close(state)

      {:error, _reason} ->
        :ok
    end

    release()
  end

  test "a client is not started against an endpoint on another origin" do
    other = untouched_server()
    server = sse_server(fn _port -> "http://127.0.0.1:#{other.port}/messages?sessionId=s1" end)
    Process.flag(:trap_exit, true)

    assert {:error, reason} =
             Client.start_link(
               transport: :sse,
               url: "http://127.0.0.1:#{server.port}",
               headers: [{"authorization", "Bearer secret"}],
               protocol_mode: :legacy_only,
               reconnect: false,
               health_check_interval: nil
             )

    assert inspect(reason) =~ "endpoint_origin_mismatch"
    refute_received {:posted_to_other_origin, _path}
    release()
  end

  describe "same_origin?/2" do
    test "compares scheme, host and effective port" do
      assert LegacySSE.same_origin?("http://example.com/a?b", "http://example.com")
      assert LegacySSE.same_origin?("http://example.com:80/a", "http://example.com")
      assert LegacySSE.same_origin?("https://example.com/a", "https://example.com:443")
      assert LegacySSE.same_origin?("http://EXAMPLE.com/a", "http://example.com")
      assert LegacySSE.same_origin?("http://[::1]:4000/a", "http://[::1]:4000")

      refute LegacySSE.same_origin?("https://example.com/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com:8080/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com.evil.test/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com@evil.test/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com./a", "http://example.com")
      refute LegacySSE.same_origin?("http://127.0.0.1/a", "http://localhost")
    end
  end
end
