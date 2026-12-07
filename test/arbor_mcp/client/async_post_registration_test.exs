defmodule Arbor.MCP.Client.AsyncPostRegistrationTest do
  @moduledoc """
  The client learns of a POST task from a message it sends itself, and the
  task may have ended by the time that message is handled. Whether its
  request was sent is decided by its `:DOWN`, not by whether it is alive.
  """

  use ExUnit.Case, async: true

  import Arbor.MCP.TestHelpers, only: [wait_until: 2]

  alias Arbor.MCP.Client
  alias Arbor.MCP.Error.TransportError
  alias Arbor.MCP.Transport.HTTP

  @request_id 7

  # A task refused a worker exits before the client queues its registration,
  # so its :DOWN is handled first and finds nothing registered.
  test "a task whose :DOWN came before its registration was never sent" do
    {task, ref} = spawn_monitor(fn -> exit(:client_lifetime_unavailable) end)
    assert_receive {:DOWN, ^ref, :process, ^task, :client_lifetime_unavailable}
    {state, reply} = state()

    assert {:noreply, state} =
             Client.handle_info({:async_post_task, ref, task, @request_id}, state)

    assert_receive {^reply,
                    {:error,
                     %TransportError{
                       reason: :not_sent,
                       details: %{cause: :client_worker_unavailable}
                     }}}

    assert state.async_post_tasks == %{}
    refute is_map_key(state.pending_requests, @request_id)
  end

  # A task an open circuit refuses reports that and ends at once: its result
  # and :DOWN are queued behind its registration, and the result answers the
  # request.
  test "a task that ended with its :DOWN still queued is registered" do
    {task, ref} = spawn_monitor(fn -> :ok end)
    wait_until(fn -> down_queued?(ref) end, timeout: 1_000)
    {state, reply} = state()

    assert {:noreply, state} =
             Client.handle_info({:async_post_task, ref, task, @request_id}, state)

    assert state.async_post_tasks == %{ref => {task, @request_id}}
    assert is_map_key(state.pending_requests, @request_id)
    refute_received {^reply, _answer}
    assert_received {:DOWN, ^ref, :process, ^task, :normal}
  end

  # Between a task's end and the delivery of its :DOWN, the task is dead and
  # no :DOWN is queued, but the monitor is still held. No step can hold a
  # process there, so this races many tasks against their registration: with
  # a check of Process.alive?/1 in place of the monitor, some twenty to forty
  # of these were answered as never sent.
  test "a task that has ended is registered while its :DOWN is still to come" do
    unregistered =
      Enum.count(1..20_000, fn _ ->
        {state, reply} = state()
        {task, ref} = spawn_monitor(fn -> :ok end)
        until_dead(task)

        {:noreply, state} =
          Client.handle_info({:async_post_task, ref, task, @request_id}, state)

        assert_receive {:DOWN, ^ref, :process, ^task, :normal}

        receive do
          {^reply, _answer} -> :ok
        after
          0 -> :ok
        end

        state.async_post_tasks != %{ref => {task, @request_id}}
      end)

    assert unregistered == 0
  end

  defp until_dead(pid), do: if(Process.alive?(pid), do: until_dead(pid), else: :ok)

  test "a running task is registered" do
    {task, ref} = spawn_monitor(fn -> Process.sleep(:infinity) end)
    {state, reply} = state()

    assert {:noreply, state} =
             Client.handle_info({:async_post_task, ref, task, @request_id}, state)

    assert state.async_post_tasks == %{ref => {task, @request_id}}
    refute_received {^reply, _answer}
    Process.exit(task, :kill)
    assert_receive {:DOWN, ^ref, :process, ^task, :killed}
  end

  defp down_queued?(ref) do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.any?(messages, &match?({:DOWN, ^ref, :process, _pid, _reason}, &1))
  end

  defp state do
    reply = make_ref()

    state = %Client{
      transport_mod: HTTP,
      transport_state: %HTTP{},
      pending_requests: %{@request_id => {{self(), reply}, :single, "tools/call"}},
      pending_batches: %{},
      cancelled_requests: MapSet.new(),
      async_post_tasks: %{}
    }

    {state, reply}
  end
end
