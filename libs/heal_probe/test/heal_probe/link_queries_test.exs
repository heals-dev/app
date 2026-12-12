defmodule HealProbe.LinkQueriesTest do
  @moduledoc "The link's query bookkeeping, driven directly: busy, deadlines, late answers."
  use ExUnit.Case, async: true

  alias Google.Protobuf.Struct
  alias HealProbe.Link
  alias Heals.V1

  # Not connected (and not waiting for a Welcome, before which these are
  # refused), so answers are computed but not transmitted.
  defp state(queries \\ %{}),
    do: %{
      status: :disconnected,
      session_id: "s",
      session_live: nil,
      queries: queries,
      query_times: [],
      refusal_logs: [],
      refusals_unlogged: 0,
      heartbeat_tag: nil,
      heartbeat_timer: nil
    }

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

  test "args with a map entry that has no value fail at most that query, never the link" do
    # Struct{fields: %{"a" => <no value>}}, as a peer can send it on the wire.
    args = Struct.decode(<<0x0A, 3, 0x0A, 1, ?a>>)
    q = {:reply, {:query, %V1.Query{query_id: "q1", name: "vm", args: args}}}

    assert {:noreply, s} = Link.handle_info(q, state())
    assert Map.has_key?(s.queries, "q1")
    assert_receive {:query_done, "q1", {:ok, _}}, 2_000
  end

  test "with four queries running, a fifth is turned away" do
    busy = state(Map.new(1..4, &{"q#{&1}", self()}))
    assert {:noreply, ^busy} = Link.handle_info(query("q5", "vm"), busy)
  end

  test "one supervision_tree query at a time; another query still runs beside it" do
    args = %{"supervisor" => "Elixir.HealProbe.Supervisor"}
    {:noreply, s} = Link.handle_info(query("t1", "supervision_tree", args), state())
    assert Map.has_key?(s.queries, "t1")

    {:noreply, s} = Link.handle_info(query("t2", "supervision_tree", args), s)
    refute Map.has_key?(s.queries, "t2")

    {:noreply, s} = Link.handle_info(query("v1", "vm"), s)
    assert Map.has_key?(s.queries, "v1")

    # Once the first has answered, the next one runs.
    {:noreply, s} = Link.handle_info({:query_done, "t1", {:ok, %{}}}, s)
    {:noreply, s} = Link.handle_info(query("t3", "supervision_tree", args), s)
    assert Map.has_key?(s.queries, "t3")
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
      assert {:noreply, after_refusal} = Link.handle_info(treat("t-over"), busy)
      assert after_refusal.treatments == busy.treatments

      assert_receive {:treatment_done,
                      %V1.TreatmentResult{
                        treatment_id: "t-over",
                        step_index: 2,
                        outcome: :OUTCOME_REJECTED,
                        reject_reason: :REJECT_REASON_RATE_LIMITED
                      }}
    end

    test "a step refused past four at once is a replay when sent again" do
      busy = Map.put(state(), :treatments, MapSet.new(1..4))
      {:noreply, s} = Link.handle_info(treat("t-over"), busy)
      assert_receive {:treatment_done, %{reject_reason: :REJECT_REASON_RATE_LIMITED}}

      # With slots free again, the same envelope still doesn't run.
      {:noreply, s} = Link.handle_info(treat("t-over"), %{s | treatments: MapSet.new()})
      assert s.treatments == MapSet.new()

      assert_receive {:treatment_done,
                      %{treatment_id: "t-over", reject_reason: :REJECT_REASON_REPLAY}}

      # Another step runs.
      {:noreply, s} = Link.handle_info(treat("t-other"), s)
      assert MapSet.size(s.treatments) == 1
    end

    test "past 1000 steps refused in a session, the link reconnects" do
      busy =
        state()
        |> Map.merge(%{
          treatments: MapSet.new(1..4),
          refused: MapSet.new(1..1000),
          addr: "healer",
          stream: nil,
          channel: nil,
          reader: nil,
          backoff: 10
        })

      {:noreply, s} = Link.handle_info(treat("t-over"), busy)
      assert s.status == :disconnected
      assert_receive {:connect, _}, 1_000
    end

    test "a running step holds a slot until its process ends" do
      {:noreply, s} = Link.handle_info(treat("t-1"), Map.put(state(), :treatments, MapSet.new()))
      assert [pid] = MapSet.to_list(s.treatments)
      assert_receive {:DOWN, _ref, :process, ^pid, _reason} = down, 5_000
      assert {:noreply, %{treatments: running}} = Link.handle_info(down, s)
      assert MapSet.size(running) == 0
    end
  end

  describe "malformed treatment requests" do
    # Any state, any number in flight: a request without an envelope is refused
    # with empty ids and the link keeps running.
    for in_flight <- [0, 3, 4, 10] do
      test "no envelope with #{in_flight} in flight is refused, never a crash" do
        s = Map.put(state(), :treatments, MapSet.new(1..unquote(in_flight)//1))

        for req <- [
              %V1.TreatmentRequest{envelope: nil},
              %V1.TreatmentRequest{}
            ] do
          assert {:noreply, s2} = Link.handle_info({:reply, {:treatment, req}}, s)
          assert s2.treatments == s.treatments

          assert_receive {:treatment_done,
                          %V1.TreatmentResult{
                            treatment_id: "",
                            outcome: :OUTCOME_REJECTED,
                            reject_reason: :REJECT_REASON_BAD_SIGNATURE
                          }}
        end
      end
    end

    test "an envelope whose payload doesn't decode is refused with empty ids when over the cap" do
      busy = Map.put(state(), :treatments, MapSet.new(1..4))
      garbage = %V1.SignedEnvelope{payload: <<255, 255, 255>>, key_id: "k", signature: "s"}

      assert {:noreply, _} =
               Link.handle_info(
                 {:reply, {:treatment, %V1.TreatmentRequest{envelope: garbage}}},
                 busy
               )

      assert_receive {:treatment_done,
                      %V1.TreatmentResult{treatment_id: "", outcome: :OUTCOME_REJECTED}}
    end
  end

  test "queries are rate limited: past 60 a minute they are answered without a worker" do
    now = System.monotonic_time(:millisecond)
    full = %{state() | query_times: List.duplicate(now, 60)}
    assert {:noreply, s} = Link.handle_info(query("q61", "vm"), full)
    assert s.queries == %{}
    refute_receive {:query_done, "q61", _}, 200

    # Older than a minute no longer counts.
    stale = %{state() | query_times: List.duplicate(now - 61_000, 60)}
    assert {:noreply, s} = Link.handle_info(query("q62", "vm"), stale)
    assert Map.has_key?(s.queries, "q62")
    assert length(s.query_times) == 1
  end

  test "refusals are logged at most 10 times a minute; the rest are counted" do
    import ExUnit.CaptureLog

    busy = Map.put(state(), :treatments, MapSet.new(1..4))

    log =
      capture_log(fn ->
        s =
          Enum.reduce(1..15, busy, fn i, acc ->
            {:noreply, acc} =
              Link.handle_info(
                {:reply, {:treatment, %V1.TreatmentRequest{envelope: envelope("t#{i}")}}},
                acc
              )

            acc
          end)

        assert length(s.refusal_logs) == 10
        assert s.refusals_unlogged == 5
      end)

    assert log |> String.split("treatment refused by the link") |> length() == 11
  end

  describe "heartbeats" do
    test "only the current session's timer ticks; a stale chain is dropped" do
      s = %{state() | heartbeat_tag: make_ref()} |> Map.put(:status, :ready)
      stale = make_ref()
      assert {:noreply, ^s} = Link.handle_info({:heartbeat, stale}, s)
      refute_receive {:heartbeat, _}, 50
    end

    test "a new Welcome cancels the previous timer, so one chain runs" do
      old_timer = Process.send_after(self(), {:heartbeat, :old}, 60_000)

      s =
        Map.merge(state(), %{
          heartbeat_tag: :old,
          heartbeat_timer: old_timer,
          backoff: 500,
          pending: %{},
          resend: MapSet.new(),
          acks?: false,
          session_id: nil,
          probe_nonce: <<1::128>>,
          heartbeat_ms: 15_000,
          stream: nil
        })

      w = %V1.Welcome{
        session_id: Base.encode16(<<1::128>>, case: :lower) <> ".s2",
        heartbeat_seconds: 60
      }

      {:noreply, s2} = Link.handle_info({:reply, {:welcome, w}}, s)
      assert Process.read_timer(old_timer) == false
      assert is_integer(Process.read_timer(s2.heartbeat_timer))
      refute s2.heartbeat_tag == :old
      Process.cancel_timer(s2.heartbeat_timer)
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
    connecting = %{s | status: :connecting}
    assert {:noreply, ^connecting} = Link.handle_info({:connect, make_ref()}, connecting)
    assert {:noreply, ^s} = Link.handle_info({:heartbeat, make_ref()}, s)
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
      session_live: nil,
      backoff: 10
    }

    {:noreply, s} = Link.handle_info({:query_done, "q1", {:error, "nope"}}, broken)
    assert s.status == :disconnected
    assert s.session_id == nil
    assert_receive {:connect, _}, 1_000
  end
end
