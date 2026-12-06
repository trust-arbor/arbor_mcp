defmodule Arbor.MCP.Client.EstablishmentReceiveStateTest do
  use ExUnit.Case, async: true

  alias Arbor.MCP.Client
  alias Arbor.MCP.Client.EraProbe

  @moduletag :capture_log

  # How long a probe or handshake waits on a transport that never answers.
  # The transport's first receive, which these tests are about, is instant,
  # and has to land well inside this wait on a loaded machine too.
  @wait 1_000

  defmodule Provider do
    @behaviour Arbor.MCP.Authorization.Provider
    @impl true
    def init(_opts), do: {:ok, %{token: "A", refreshes: 0}}
    @impl true
    def get_token(state), do: {:ok, state.token, state}
    @impl true
    def handle_unauthorized(_www, _scopes, state),
      do: {:ok, "B", %{state | token: "B", refreshes: state.refreshes + 1}}

    @impl true
    def handle_forbidden(www, scopes, state), do: handle_unauthorized(www, scopes, state)
  end

  defmodule ReceiveTransport do
    @behaviour Arbor.MCP.Transport
    @impl true
    def connect(opts),
      do: {:ok, %{owner: opts[:test_pid], token: "A", failure: opts[:failure] || :closed}}

    @impl true
    def send_message(_message, state), do: {:ok, state}
    @impl true
    def receive_message(state), do: receive_message(state, :infinity)

    def receive_message(%{token: "A"} = state, _timeout) do
      notification = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/message"})
      {:ok, notification, %{state | token: "B"}}
    end

    def receive_message(state, _timeout), do: {:error, state.failure}
    @impl true
    def connected?(_state), do: true
    @impl true
    def close(state) do
      send(state.owner, {:closed_receive_transport, state})
      :ok
    end
  end

  defmodule BlockingReceiveTransport do
    @behaviour Arbor.MCP.Transport
    @impl true
    defdelegate connect(opts), to: ReceiveTransport
    @impl true
    defdelegate send_message(message, state), to: ReceiveTransport
    @impl true
    defdelegate connected?(state), to: ReceiveTransport
    @impl true
    defdelegate close(state), to: ReceiveTransport

    @impl true
    def receive_message(%{token: "A"} = state), do: ReceiveTransport.receive_message(state)

    def receive_message(_state) do
      receive do
        :response_that_never_arrives -> {:error, :unexpected_response}
      end
    end
  end

  for transport <- [ReceiveTransport, BlockingReceiveTransport] do
    test "probe retains notification state on #{transport} receive failure" do
      {:ok, state} = unquote(transport).connect(test_pid: self())

      assert {:error, _, latest} =
               EraProbe.probe(unquote(transport), state, era_probe_timeout: @wait)

      assert latest.token == "B"
    end

    for mode <- [:modern_only, :prefer_modern, :legacy_only, :prefer_legacy] do
      test "#{mode} cleanup retains #{transport} state on receive failure" do
        assert {:error, _} =
                 Client.start_link(
                   transport: unquote(transport),
                   test_pid: self(),
                   protocol_mode: unquote(mode),
                   era_probe_timeout: @wait,
                   handshake_timeout: @wait,
                   reconnect: false,
                   health_check_interval: nil
                 )

        assert_receive {:closed_receive_transport, %{token: "B"}}
      end
    end
  end

  defmodule WaitingTransport do
    @behaviour Arbor.MCP.Transport
    @impl true
    def connect(_opts), do: {:ok, %{}}
    @impl true
    def send_message(_message, state), do: {:ok, state}

    # As Streamable HTTP does while it has no stream to read: it waits, then
    # says it is still waiting.
    @impl true
    def receive_message(_state) do
      receive do
      after
        20 -> {:error, :waiting_for_session}
      end
    end

    @impl true
    def connected?(_state), do: true
    @impl true
    def close(_state), do: :ok
  end

  test "a transport still waiting for its stream ends the probe as a timeout" do
    {:ok, state} = WaitingTransport.connect([])

    # Not {:transport_error, :waiting_for_session} after the first 20 ms.
    assert {:error, {:probe_timeout, _reason}, ^state} =
             EraProbe.probe(WaitingTransport, state, era_probe_timeout: 100)
  end

  test "a transport timeout error retains the last received probe state" do
    {:ok, state} = ReceiveTransport.connect(test_pid: self(), failure: {:timeout_error, :silent})

    assert {:error, {:probe_timeout, :silent}, %{token: "B"}} =
             EraProbe.probe(ReceiveTransport, state, [])
  end

  for {mode, first_method, fallback_method} <- [
        {:prefer_modern, "server/discover", "initialize"},
        {:prefer_legacy, "initialize", "server/discover"}
      ] do
    test "#{mode} carries refreshed HTTP credentials into its fallback" do
      mode = unquote(mode)
      bypass = Bypass.open()
      {:ok, requests} = Agent.start_link(fn -> [] end)
      first_method = unquote(first_method)

      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        token = Plug.Conn.get_req_header(conn, "authorization")
        Agent.update(requests, &[{request["method"], token} | &1])

        if request["method"] == first_method and token == ["Bearer A"] do
          conn
          |> Plug.Conn.put_resp_header("www-authenticate", "Bearer")
          |> Plug.Conn.resp(401, "")
        else
          respond(conn, request, mode)
        end
      end)

      assert {:ok, client} =
               Client.start_link(
                 transport: :http,
                 url: "http://127.0.0.1:#{bypass.port}/mcp",
                 use_sse: true,
                 auth_provider: {Provider, []},
                 protocol_mode: mode,
                 # The server answers every exchange, so the probe never
                 # runs to this bound, however slow the machine.
                 era_probe_timeout: 10_000,
                 # Bypass ports are reused, and an earlier test's server on
                 # this port may have been observed in the other era.
                 reset_era_cache: true,
                 reconnect: false,
                 health_check_interval: nil
               )

      fallback_method = unquote(fallback_method)
      assert {fallback_method, ["Bearer B"]} in Agent.get(requests, & &1)
      refute {fallback_method, ["Bearer A"]} in Agent.get(requests, & &1)
      state = :sys.get_state(client)
      assert state.transport_state.auth_provider_state == %{token: "B", refreshes: 1}
      assert state.transport_state.access_token == "B"
      assert state.transport_state.rejected_generation > 0

      Client.stop(client)
    end
  end

  # A server that predates server/discover: evidence of the legacy era.
  # A server that accepts the probe and never answers it counts as a legacy
  # one. The transport says every 500 ms that it has no stream to read yet,
  # which is not the probe's failure: the probe ends at its own bound, and
  # the client initializes.
  test "prefer_modern initializes after a probe that is accepted and never answered" do
    bypass = Bypass.open()

    Bypass.stub(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      respond(conn, Jason.decode!(body), :silent_probe)
    end)

    assert {:ok, client} =
             Client.start_link(
               transport: :http,
               url: "http://127.0.0.1:#{bypass.port}/mcp",
               use_sse: true,
               protocol_mode: :prefer_modern,
               # Past the transport's 500 ms report.
               era_probe_timeout: 700,
               reset_era_cache: true,
               reconnect: false,
               health_check_interval: nil
             )

    assert {:ok, "2025-11-25"} = Client.negotiated_version(client)
    Client.stop(client)
  end

  defp respond(conn, %{"method" => "server/discover", "id" => id}, :prefer_modern),
    do: json(conn, %{"id" => id, "error" => %{"code" => -32601, "message" => "Method not found"}})

  defp respond(conn, %{"method" => "initialize", "id" => id}, :prefer_legacy),
    do: json(conn, %{"id" => id, "error" => %{"code" => -32601, "message" => "Modern only"}})

  defp respond(conn, %{"method" => "server/discover"}, :silent_probe),
    do: Plug.Conn.resp(conn, 202, "")

  defp respond(conn, %{"method" => "initialize"} = request, :silent_probe),
    do: respond(conn, request, :prefer_modern)

  defp respond(conn, %{"method" => "server/discover", "id" => id}, :prefer_legacy) do
    json(conn, %{
      "id" => id,
      "result" => %{
        "resultType" => "complete",
        "supportedVersions" => ["2026-07-28"],
        "capabilities" => %{},
        "ttlMs" => 60_000,
        "cacheScope" => "private"
      }
    })
  end

  defp respond(conn, %{"method" => "initialize", "id" => id}, :prefer_modern) do
    json(conn, %{
      "id" => id,
      "result" => %{
        "protocolVersion" => "2025-11-25",
        "capabilities" => %{},
        "serverInfo" => %{"name" => "legacy", "version" => "1"}
      }
    })
  end

  defp respond(conn, _notification, _mode), do: Plug.Conn.resp(conn, 202, "")

  defp json(conn, response) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, Jason.encode!(Map.put(response, "jsonrpc", "2.0")))
  end
end
