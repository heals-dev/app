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

  test "a reused query_id is answered with an error and starts no second worker" do
    running = state(%{"q1" => self()})
    assert {:noreply, ^running} = Link.handle_info(query("q1", "vm"), running)
    refute_receive {:query_done, "q1", _}, 200
  end

  describe "treatments in flight" do
    defp envelope(id) do
      step = %V1.TreatmentStep{treatment_id: id, step_index: 2, patient: "p", remedy: "r"}
      %V1.SignedEnvelope{payload: V1.TreatmentStep.encode(step), key_id: "k", signature: "s"}
    end

    defp treat(id), do: {:reply, {:treatment, %V1.TreatmentRequest{envelope: envelope(id)}}}

    test "past four at once, a step is refused as rate limited without starting work" do
      busy = Map.put(state(), :treatments, MapSet.new(1..4))
      assert {:noreply, ^busy} = Link.handle_info(treat("t-over"), busy)

      assert_receive {:treatment_done,
                      %V1.TreatmentResult{
                        treatment_id: "t-over",
                        step_index: 2,
                        outcome: :OUTCOME_REJECTED,
                        reject_reason: :REJECT_REASON_RATE_LIMITED
                      }}
    end

    test "a running step holds a slot until its process ends" do
      {:noreply, s} = Link.handle_info(treat("t-1"), Map.put(state(), :treatments, MapSet.new()))
      assert [pid] = MapSet.to_list(s.treatments)
      assert_receive {:DOWN, _ref, :process, ^pid, _reason} = down, 5_000
      assert {:noreply, %{treatments: running}} = Link.handle_info(down, s)
      assert MapSet.size(running) == 0
    end
  end

  test "the healer's heartbeat interval is held to 1 s..1 h; 0 means the default" do
    assert Link.heartbeat_ms(0) == 15_000
    assert Link.heartbeat_ms(1) == 1_000
    assert Link.heartbeat_ms(60) == 60_000
    assert Link.heartbeat_ms(4_294_967_295) == 3_600_000
    # The largest value is still a valid timer.
    ref = Process.send_after(self(), :hb, Link.heartbeat_ms(4_294_967_295))
    assert is_integer(Process.cancel_timer(ref))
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
