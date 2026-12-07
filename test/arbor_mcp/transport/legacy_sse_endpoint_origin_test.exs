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

  # Another origin. It tells the test of any POST it receives.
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

    test "on another port is refused" do
      other = untouched_server()
      server = sse_server(fn _port -> "http://127.0.0.1:#{other.port}/messages?sessionId=s1" end)

      assert {:error, :endpoint_origin_mismatch} = connect(server)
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

  # A stream that has sent a further event is waiting for it to be
  # acknowledged and cannot be stopped in time; it is killed. The caller,
  # which does not trap exits here, must get the error and nothing else.
  test "an endpoint on another origin followed at once by an event fails the same way" do
    bypass = Bypass.open()

    Bypass.stub(bypass, "GET", "/sse", fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} =
        Plug.Conn.chunk(
          conn,
          "event: endpoint\ndata: http://127.0.0.1:1/messages?sessionId=s1\n\n" <>
            "event: message\ndata: {}\n\n"
        )

      receive do
      after
        3_000 -> conn
      end
    end)

    on_exit(fn -> Bypass.pass(bypass) end)

    assert {:error, reason} = connect(bypass)

    assert reason == :endpoint_origin_mismatch or
             match?({:cleanup_failed, :endpoint_origin_mismatch, _cleanup}, reason)

    assert {:messages, []} = Process.info(self(), :messages)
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

  describe "endpoint_post_url/3" do
    @url "http://127.0.0.1:4000"

    test "keeps every path on the configured origin" do
      for {data, path} <- [
            {"/messages?sessionId=s1", "/messages"},
            {"/v1:mcp/messages?sessionId=s1", "/v1:mcp/messages"},
            {"//other.test/messages?sessionId=s1", "//other.test/messages"},
            {"//other.test:9/messages?sessionId=s1", "//other.test:9/messages"},
            {"/http://other.test/messages?sessionId=s1", "/http://other.test/messages"},
            {"//http://other.test/messages?sessionId=s1", "//http://other.test/messages"},
            {"/\\other.test/messages?sessionId=s1", "/\\other.test/messages"}
          ] do
        assert {:ok, post_url, "s1"} = LegacySSE.endpoint_post_url(data, @url, nil)
        uri = URI.parse(post_url)
        assert {uri.scheme, uri.host, uri.port, uri.path} == {"http", "127.0.0.1", 4000, path}
      end
    end

    test "refuses an absolute URL on any other origin" do
      for data <- [
            "http://other.test/messages?sessionId=s1",
            "http://127.0.0.1:4001/messages?sessionId=s1",
            "https://127.0.0.1:4000/messages?sessionId=s1",
            "http://localhost:4000/messages?sessionId=s1",
            "http://127.0.0.1:4000@other.test/messages?sessionId=s1",
            "http://127.0.0.1:4000\\@other.test/messages?sessionId=s1",
            "http://127.0.0.1.other.test:4000/messages?sessionId=s1",
            "http://127.0.0.1%2eother.test/messages?sessionId=s1",
            "http://127.0.0.1./messages?sessionId=s1",
            "http://[::1]:4000/messages?sessionId=s1"
          ] do
        assert {:error, :endpoint_origin_mismatch} = LegacySSE.endpoint_post_url(data, @url, nil),
               data
      end
    end

    test "never names another origin, whatever else it makes of the data" do
      for data <- [
            "HTTP://OTHER.test/messages?sessionId=s1",
            "http:///messages?sessionId=s1",
            "http://other.test@/messages?sessionId=s1",
            "messages?sessionId=s1",
            "http://127.0.0.1:4000/messages?sessionId=s1\nhttp://other.test/",
            " http://other.test/messages?sessionId=s1 ",
            "http://127.0.0.1:4000/messages?sessionId=s1#@other.test"
          ] do
        case LegacySSE.endpoint_post_url(data, @url, nil) do
          {:ok, post_url, _session_id} ->
            uri = URI.parse(post_url)
            assert {uri.scheme, uri.host, uri.port} == {"http", "127.0.0.1", 4000}, data

          {:error, reason} ->
            assert reason in [:endpoint_origin_mismatch, :invalid_endpoint_event], data
        end
      end
    end

    test "accepts the configured origin however it is written" do
      for {url, data} <- [
            {"http://example.com", "http://example.com:80/m?sessionId=s1"},
            {"http://example.com:80", "http://example.com/m?sessionId=s1"},
            {"https://example.com", "https://example.com:443/m?sessionId=s1"},
            {"http://Example.COM/mcp", "http://example.com/m?sessionId=s1"},
            {"http://example.com/mcp", "http://EXAMPLE.com/m?sessionId=s1"},
            {"http://[::1]:4000", "http://[::1]:4000/m?sessionId=s1"},
            {"http://[::1]", "http://[::1]:80/m?sessionId=s1"}
          ] do
        assert {:ok, _post_url, "s1"} = LegacySSE.endpoint_post_url(data, url, nil), data
      end
    end

    test "resolves a path and :post_path against an IPv6 origin" do
      assert {:ok, "http://[::1]:4000/m?sessionId=s1", "s1"} =
               LegacySSE.endpoint_post_url("/m?sessionId=s1", "http://[::1]:4000", nil)

      assert {:ok, "http://[::1]:4000/inbox?sessionId=s1", "s1"} =
               LegacySSE.endpoint_post_url(
                 "http://other.test/m?sessionId=s1",
                 "http://[::1]:4000",
                 "/inbox"
               )
    end

    test "with :post_path keeps the configured origin and the advertised query" do
      for data <- [
            "http://other.test/m?sessionId=s1&x=//evil.test",
            "/m?sessionId=s1&x=//evil.test"
          ] do
        assert {:ok, post_url, "s1"} = LegacySSE.endpoint_post_url(data, @url, "/inbox")
        assert post_url == "http://127.0.0.1:4000/inbox?sessionId=s1&x=//evil.test"
      end

      for post_path <- ["//other.test/inbox", "/http://other.test/inbox", "/\\other.test"] do
        assert {:ok, post_url, "s1"} =
                 LegacySSE.endpoint_post_url("/m?sessionId=s1", @url, post_path)

        assert LegacySSE.same_origin?(post_url, @url), post_path
      end
    end
  end

  describe "same_origin?/2" do
    test "compares scheme, host and effective port" do
      assert LegacySSE.same_origin?("http://example.com/a?b", "http://example.com")
      assert LegacySSE.same_origin?("http://example.com:80/a", "http://example.com")
      assert LegacySSE.same_origin?("https://example.com/a", "https://example.com:443")
      assert LegacySSE.same_origin?("http://EXAMPLE.com/a", "http://example.com")
      assert LegacySSE.same_origin?("http://[::1]:4000/a", "http://[::1]:4000")
      assert LegacySSE.same_origin?("HTTP://example.com/a", "http://example.com")

      refute LegacySSE.same_origin?("https://example.com/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com:8080/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com.evil.test/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com@evil.test/a", "http://example.com")
      refute LegacySSE.same_origin?("http://example.com./a", "http://example.com")
      refute LegacySSE.same_origin?("http://127.0.0.1/a", "http://localhost")
    end

    test "is false when either names no origin" do
      refute LegacySSE.same_origin?("not-a-url", "not-a-url")
      refute LegacySSE.same_origin?("http:///a", "http:///b")
      refute LegacySSE.same_origin?("/a", "/a")
      refute LegacySSE.same_origin?("ftp://example.com/a", "ftp://example.com/b")
      # The Kelvin sign is not the letter K.
      refute LegacySSE.same_origin?("http://\u212A.example.com/a", "http://k.example.com")
    end
  end
end
