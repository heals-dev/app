defmodule HealProbe.LinkQueriesTest do
  @moduledoc "The link's query bookkeeping, driven directly: busy, deadlines, late answers."
  use ExUnit.Case, async: true

  alias HealProbe.Link
  alias Heals.V1

  # Not connected, so answers are computed but not transmitted.
  defp state(queries \\ %{}), do: %{status: :connecting, queries: queries}

  defp query(id, name, args \\ %{}),
    do:
      {:reply,
       {:query, %V1.Query{query_id: id, name: name, args: HealProtocol.JSON.to_struct(args)}}}

  test "a query runs in a worker that reports back to the link" do
    {:noreply, s} = Link.handle_info(query("q1", "vm"), state())
    assert Map.has_key?(s.queries, "q1")

    # In this test the link is the test process, so the worker reports here.
    assert_receive {:query_done, "q1", {:ok, %{"process_count" => _}}}, 2_000
    {:noreply, s} = Link.handle_info({:query_done, "q1", {:ok, %{}}}, s)
    assert s.queries == %{}
  end

  test "with four queries running, a fifth is turned away" do
    busy = state(Map.new(1..4, &{"q#{&1}", self()}))
    assert {:noreply, ^busy} = Link.handle_info(query("q5", "vm"), busy)
  end

  test "a query past its deadline is killed and forgotten; its late answer is dropped" do
    worker = spawn(fn -> Process.sleep(:infinity) end)
    {:noreply, s} = Link.handle_info({:query_deadline, "slow"}, state(%{"slow" => worker}))

    refute Process.alive?(worker)
    assert s.queries == %{}
    assert {:noreply, ^s} = Link.handle_info({:query_done, "slow", {:ok, %{}}}, s)
    assert {:noreply, ^s} = Link.handle_info({:query_deadline, "slow"}, s)
  end

  test "stray messages for another state are ignored" do
    s = state()
    assert {:noreply, ^s} = Link.handle_info(:connect, s)
    assert {:noreply, ^s} = Link.handle_info(:heartbeat, s)
    assert {:noreply, ^s} = Link.handle_info({:reply, {:heartbeat, %V1.Heartbeat{}}}, s)
    assert {:noreply, ^s} = Link.handle_info(:unexpected, s)
  end

  test "if sending an answer fails, the link drops to disconnected and schedules a reconnect" do
    broken = %{
      status: :ready,
      queries: %{"q1" => self()},
      stream: :broken,
      channel: nil,
      reader: nil,
      session_id: "s",
      backoff: 10
    }

    {:noreply, s} = Link.handle_info({:query_done, "q1", {:error, "nope"}}, broken)
    assert s.status == :disconnected
    assert s.session_id == nil
    assert_receive :connect, 1_000
  end
end
