defmodule Healer.Healing.RedeliveryTest do
  @moduledoc """
  A result the probe sends again after a reconnect (protocol 1.4) names the
  session its step arrived on. The executor takes it only when that is the
  bound session and the new session has the same sender, and then binds the
  treatment to the new session, so the next steps and any undo go there.
  """
  use Healer.DataCase, async: false

  alias Healer.Healing
  alias Healer.Healing.{Executor, IntentLog, Treatment}
  alias Heals.V1

  @moduletag :capture_log

  setup %{patient: p} do
    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing,
        step_timeout_ms: 300,
        containment_step_timeout_ms: 300,
        settle_ms: 100,
        grace_ms: 0,
        late_result_ms: 800
      )
    )

    on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
    session(p, "bound", "patient:" <> p)
    :ok
  end

  # A session whose stream hands every step it is sent to this test, tagged
  # with the session's id.
  defp session(p, id, principal) do
    test = self()

    stream = %{
      __interface__: %{
        send_reply: fn _stream, %V1.HealerMessage{body: {:treatment, req}}, _opts ->
          send(test, {:sent, id, req})
        end
      }
    }

    {:ok, _} =
      Registry.register(Healer.SessionRegistry, p, %{
        session_id: id,
        principal: principal,
        remedies: ["bump", "drain"],
        stream: stream
      })
  end

  defp start(p, steps) do
    t =
      Repo.insert!(%Treatment{
        patient: p,
        runbook: "redelivery",
        level: 2,
        steps:
          Enum.map(steps, &%{"remedy" => &1, "params" => %{}, "reversibility" => "reversible"}),
        state: "approved",
        decision: "auto",
        session_id: "bound"
      })

    {:ok, pid} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})
    {t, pid}
  end

  defp step(%V1.TreatmentRequest{envelope: env}), do: V1.TreatmentStep.decode(env.payload)

  defp events(id), do: id |> IntentLog.for_treatment() |> Enum.map(& &1.event)

  defp applied(t, i, claimed),
    do: %V1.TreatmentResult{
      treatment_id: t.id,
      step_index: i,
      outcome: :OUTCOME_APPLIED,
      undo_ref: "ref-#{i}",
      session_id: claimed
    }

  test "a result sent again on a new session of the same sender is taken, and the next step goes there",
       %{patient: p} do
    {t, pid} = start(p, ["bump", "drain"])
    assert_receive {:sent, "bound", first}, 1_000
    assert step(first).session_id == "bound"

    # The link dropped before the answer; the probe reconnected and sends it again.
    session(p, "fresh", "patient:" <> p)
    send(pid, {:redelivered_result, "fresh", "patient:" <> p, applied(t, 0, "bound")})

    assert_receive {:sent, "fresh", second}, 1_000
    assert %{step_index: 1, session_id: "fresh", remedy: "drain"} = step(second)

    rebound = Enum.find(IntentLog.for_treatment(t.id), &(&1.event == "rebound"))

    assert rebound.data == %{
             "from" => "bound",
             "to" => "fresh",
             "reason" => "result_redelivered"
           }

    assert Repo.get!(Treatment, t.id).session_id == "fresh"
    assert [%{"outcome" => "applied"}, _] = Repo.get!(Treatment, t.id).steps
  end

  test "from another sender it is ignored", %{patient: p} do
    {t, pid} = start(p, ["bump"])
    assert_receive {:sent, "bound", _}, 1_000

    session(p, "other", "patient:someone-else")
    send(pid, {:redelivered_result, "other", "patient:someone-else", applied(t, 0, "bound")})

    # Still no answer: the step's outcome becomes unknown.
    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)
    refute "rebound" in events(t.id)
    assert Repo.get!(Treatment, t.id).session_id == "bound"
  end

  test "naming a session the treatment isn't bound to, it is ignored", %{patient: p} do
    {t, pid} = start(p, ["bump"])
    assert_receive {:sent, "bound", _}, 1_000

    session(p, "fresh", "patient:" <> p)
    send(pid, {:redelivered_result, "fresh", "patient:" <> p, applied(t, 0, "elsewhere")})
    send(pid, {:redelivered_result, "fresh", "patient:" <> p, applied(t, 0, "")})

    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)
    refute "rebound" in events(t.id)
  end

  test "a step not waited for is not taken", %{patient: p} do
    {t, pid} = start(p, ["bump"])
    assert_receive {:sent, "bound", _}, 1_000

    session(p, "fresh", "patient:" <> p)
    send(pid, {:redelivered_result, "fresh", "patient:" <> p, applied(t, 5, "bound")})

    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)
    refute "rebound" in events(t.id)
  end

  test "a step whose outcome was unknown is settled, and its undo goes to the new session",
       %{patient: p} do
    {t, pid} = start(p, ["bump"])
    assert_receive {:sent, "bound", _}, 1_000
    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)

    session(p, "fresh", "patient:" <> p)
    send(pid, {:redelivered_result, "fresh", "patient:" <> p, applied(t, 0, "bound")})

    assert_receive {:sent, "fresh", undo}, 2_000
    assert %{step_index: 1000, action: :ACTION_ROLLBACK, undo_ref: "ref-0"} = step(undo)

    send(
      pid,
      {:treatment_result, "fresh",
       %V1.TreatmentResult{treatment_id: t.id, step_index: 1000, outcome: :OUTCOME_ROLLED_BACK}}
    )

    eventually(fn -> Repo.get!(Treatment, t.id).state == "rolled_back" end, 3_000)
    assert "rebound" in events(t.id)
    assert "applied_late" in events(t.id)
  end

  test "without a bound session's sender nothing is taken", %{patient: p} do
    t =
      Repo.insert!(%Treatment{
        patient: p,
        runbook: "redelivery",
        level: 2,
        steps: [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}],
        state: "approved",
        decision: "auto",
        session_id: "gone"
      })

    {:ok, pid} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})
    send(pid, {:redelivered_result, "bound", "patient:" <> p, applied(t, 0, "gone")})

    eventually(
      fn -> Repo.get!(Treatment, t.id).state in ~w(rolled_back rollback_failed) end,
      3_000
    )

    refute "rebound" in events(t.id)
  end

  describe "after the healer restarted" do
    defp interrupted(p, attrs \\ []) do
      Repo.insert!(
        struct!(
          %Treatment{
            patient: p,
            runbook: "redelivery",
            level: 2,
            steps: [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}],
            state: "interrupted",
            decision: "auto",
            session_id: "bound"
          },
          attrs
        )
      )
    end

    test "a result naming the bound session is recorded once, and said in the reason",
         %{patient: p} do
      t = interrupted(p)
      r = applied(t, 0, "bound")

      assert :recorded = Healing.result_after_restart(r, p, "patient:" <> p)
      assert :ignored = Healing.result_after_restart(r, p, "patient:" <> p)

      assert [%{data: data}] =
               Enum.filter(IntentLog.for_treatment(t.id), &(&1.event == "result_after_restart"))

      assert data == %{
               "step" => 0,
               "outcome" => "applied",
               "undo_ref" => "ref-0",
               "detail" => "",
               "reported_by" => "patient:" <> p
             }

      assert Repo.get!(Treatment, t.id).reason =~ "roll it back if needed"

      # Another step's result is its own entry; a failed one asks for nothing.
      assert :recorded =
               Healing.result_after_restart(
                 %{applied(t, 1, "bound") | outcome: :OUTCOME_FAILED},
                 p,
                 "patient:" <> p
               )

      refute Repo.get!(Treatment, t.id).reason =~ "roll it back"
    end

    test "anything else is ignored", %{patient: p} do
      t = interrupted(p)
      other = interrupted(p, state: "kept")
      unbound = interrupted(p, session_id: nil)

      for {r, patient} <- [
            # Another session than the bound one.
            {applied(t, 0, "elsewhere"), p},
            # Another patient's probe.
            {applied(t, 0, "bound"), "someone-else"},
            # Not interrupted, or never bound.
            {applied(other, 0, "bound"), p},
            {applied(unbound, 0, "bound"), p},
            # No such treatment, or not an id at all.
            {applied(%{t | id: Ecto.UUID.generate()}, 0, "bound"), p},
            {%{applied(t, 0, "bound") | treatment_id: "not-an-id"}, p}
          ] do
        assert :ignored = Healing.result_after_restart(r, patient, "patient:" <> p)
      end

      refute "result_after_restart" in events(t.id)
    end
  end
end
