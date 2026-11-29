defmodule Arbor.MCP.Integration.LegacyHTTPNotificationsTest do
  use ExUnit.Case, async: false

  alias Arbor.MCP.Client
  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Server
  alias Arbor.MCP.Server.{Context, Runtime}

  @moduletag :integration

  @doc false
  def handle_sse_event(_event, _measurements, metadata, owner) do
    send(owner, {:sse_event, metadata.event_type})
  end

  defmodule Handler do
    use Arbor.MCP.Server.Handler

    @impl true
    def init(opts), do: {:ok, %{owner: Keyword.fetch!(opts, :owner)}}

    @impl true
    def handle_list_tools(_cursor, state) do
      tools =
        for name <- ["progress", "change"] do
          %{name: name, inputSchema: %{type: "object"}}
        end

      {:ok, tools, nil, state}
    end

    @impl true
    def handle_call_tool("progress", _args, state) do
      context_result = Context.report_progress(1, 2)

      outcome =
        case context_result do
          {:error, :request_not_streaming} ->
            Server.notify_progress(self(), Context.progress_token(), 1, 2)

          result ->
            result
        end

      send(
        state.owner,
        {:server_progress, self(), Context.progress_token(), context_result, outcome}
      )

      receive do
        :release_progress -> {:ok, %{content: []}, state}
      after
        5_000 -> {:error, "test did not release progress tool", state}
      end
    end

    def handle_call_tool("change", _args, state) do
      outcome = Server.notify_tools_changed(self())
      send(state.owner, {:server_list_changed, outcome})
      {:ok, %{content: []}, state}
    end
  end

  defmodule ClientHandler do
    @behaviour Arbor.MCP.Client.Handler

    @impl true
    def init(opts), do: {:ok, Keyword.fetch!(opts, :owner)}

    @impl true
    def handle_ping(owner), do: {:ok, %{}, owner}

    @impl true
    def handle_list_roots(owner), do: {:ok, [], owner}

    @impl true
    def handle_create_message(_params, owner), do: {:error, "unused", owner}

    @impl true
    def handle_progress(request_id, params, owner) do
      send(owner, {:client_progress, request_id, params})
      {:ok, owner}
    end
  end

  test "legacy Streamable HTTP GET stream delivers progress and list changes" do
    pair = start_pair(true)
    client = pair.client

    try do
      token = "legacy-get-progress"
      {:ok, listener} = Client.subscribe_notifications(client, %{"toolsListChanged" => true})

      progress = run_progress(client, token, progress_token: token)

      assert {:ok, _} = Client.call_tool(client, "change", %{}, timeout: 5_000)
      assert_receive {:server_list_changed, change_outcome}, 1_000

      list_change =
        receive do
          {:ex_mcp_notification, ^listener, "notifications/tools/list_changed", _params} -> :ok
        after
          1_000 -> :missing
        end

      assert :ok = Client.unsubscribe_notifications(listener)
      assert {progress, change_outcome, list_change} == {{{:ok, :ok}, :ok}, :ok, :ok}
    after
      close_pair(pair)
    end
  end

  test "legacy POST request stream delivers progress with explicit _meta token" do
    pair = start_pair(false)

    try do
      assert {{:ok, :ok}, :ok} =
               run_progress(pair.client, "legacy-post-progress",
                 meta: %{"progressToken" => "legacy-post-progress"}
               )
    after
      close_pair(pair)
    end
  end

  defp run_progress(client, token, opts) do
    task =
      Task.async(fn ->
        Client.call_tool(client, "progress", %{}, [timeout: 5_000, format: :map] ++ opts)
      end)

    assert_receive {:server_progress, worker, ^token, context_result, outcome}, 2_000

    received =
      receive do
        {:client_progress, _request_id, %{"progressToken" => ^token, "progress" => 1}} -> :ok
      after
        1_000 -> :missing
      end

    send(worker, :release_progress)
    assert {:ok, _} = Task.await(task, 5_000)
    {{context_result, outcome}, received}
  end

  defp start_pair(use_sse) do
    root =
      start_supervised!(
        {Runtime,
         handler: Handler,
         handler_args: [owner: self()],
         transport: :mounted_http,
         protocol_mode: :legacy_only}
      )

    port = free_port()
    ref = {:legacy_http_notifications_repro, System.unique_integer([:positive])}

    {:ok, _listener} =
      Plug.Cowboy.http(
        HttpPlug,
        [
          runtime: root,
          path: "/mcp",
          protocol_mode: :legacy_only,
          sse_mode: :stream,
          allowed_origins: ["http://127.0.0.1:#{port}"]
        ],
        ip: {127, 0, 0, 1},
        port: port,
        ref: ref
      )

    telemetry_id = "legacy-http-repro-#{System.unique_integer([:positive])}"
    owner = self()

    :ok =
      :telemetry.attach(
        telemetry_id,
        [:arbor_mcp, :transport, :sse, :event],
        &__MODULE__.handle_sse_event/4,
        owner
      )

    {:ok, client} =
      Client.start_link(
        transport: :http,
        url: "http://127.0.0.1:#{port}/mcp",
        protocol_mode: :legacy_only,
        protocol_version: "2025-11-25",
        use_sse: use_sse,
        health_check_interval: nil,
        handler: {ClientHandler, [owner: self()]}
      )

    assert {:ok, "2025-11-25"} = Client.negotiated_version(client)
    if use_sse, do: assert_receive({:sse_event, "connected"}, 2_000)
    %{client: client, ref: ref, telemetry_id: telemetry_id}
  end

  defp close_pair(pair) do
    if Process.alive?(pair.client), do: Client.stop(pair.client)
    Plug.Cowboy.shutdown(pair.ref)
    :telemetry.detach(pair.telemetry_id)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end
