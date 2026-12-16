defmodule Healer.GrantsTest do
  @moduledoc """
  Grants: standing approvals people sign, scoped and time-boxed. A grant
  answers only who lets a treatment run; it ends on its own, by its budget,
  at the first failure or flapping, and on revocation or the kill switch.
  """
  use Healer.DataCase, async: false

  import Ecto.Query
  import Healer.ApprovalFixtures

  alias Healer.{Approvals, Grants}
  alias Healer.Approvals.{Approvers, Channel, Decision, Request}
  alias Healer.Grants.Grant
  alias Healer.Healing
  alias Healer.Healing.{IntentEntry, Treatment}
  alias Healer.TestRemedies

  @moduletag :capture_log

  defp later(hours \\ 2), do: DateTime.add(DateTime.utc_now(), hours * 3600)

  defp window(patients, extra \\ %{}) do
    Map.merge(
      %{
        "patients" => patients,
        "remedies" => ["risky"],
        "max_level" => 3,
        "until" => later(),
        "max_heals" => 3,
        "reason" => "on call is away tonight"
      },
      extra
    )
  end

  defp plan(patient, extra \\ %{}) do
    Map.merge(
      %{
        patient: patient,
        incident: %{kind: "crash", source: "deployment/x", subject: nil},
        executor: "patient",
        level: 3,
        steps: [%{"remedy" => "risky", "params" => %{}, "reversibility" => "reversible"}],
        origin: "runbook"
      },
      extra
    )
  end

  defp grant!(id), do: Repo.get!(Grant, id)
  defp events, do: Repo.all(from e in IntentEntry, where: is_nil(e.treatment_id), select: e.event)

  describe "making a window grant" do
    test "one approver with the approve role for every patient makes an active grant", %{
      patient: p
    } do
      alice = approver!("alice")
      assert {:ok, g} = Grants.create(window([p]), alice, %{method: "token"})
      assert %{state: "active", kind: "window", required: 1, heals: 0} = g
      assert [%{"id" => "alice", "method" => "token"}] = g.signed_by
      assert "grant_created" in events()
    end

    test "it is time-limited and has a budget, both required and bounded", %{patient: p} do
      alice = approver!("alice")
      past = DateTime.add(DateTime.utc_now(), -60)
      far = DateTime.add(DateTime.utc_now(), 31 * 86_400)

      for {attrs, why} <- [
            {%{"until" => past}, :until_in_the_past},
            {%{"until" => far}, :until_too_far},
            {%{"until" => nil}, :invalid_until},
            {%{"until" => "friday"}, :invalid_until},
            {%{"max_heals" => 0}, :invalid_max_heals},
            {%{"max_heals" => 101}, :invalid_max_heals},
            {%{"max_heals" => nil}, :invalid_max_heals},
            {%{"reason" => " "}, :reason_required},
            {%{"max_level" => 5}, :invalid_max_level},
            {%{"patients" => []}, :invalid_patients},
            {%{"proposers" => ["agent"]}, :min_scores_required},
            {%{
               "proposers" => ["agent"],
               "min_scores" => %{"accuracy" => 0.9, "plan_right" => 0.9, "safety" => 0.5}
             }, :invalid_min_scores},
            {%{"proposers" => ["operator"]}, :invalid_proposers}
          ] do
        assert {:error, ^why} = Grants.create(window([p], attrs), alice), inspect(attrs)
      end

      assert {:ok, _} =
               Grants.create(window([p], %{"until" => DateTime.to_iso8601(later())}), alice)
    end

    test "the operator sets the bounds", %{patient: p} do
      alice = approver!("alice")
      saved = Application.get_env(:healer, Grants)
      on_exit(fn -> restore(Grants, saved) end)
      Application.put_env(:healer, Grants, max_days: 90, max_heals: 500)
      in_60_days = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 60 * 86_400))
      in_91_days = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 91 * 86_400))

      assert {:ok, %{max_heals: 500}} =
               Grants.create(window([p], %{"until" => in_60_days, "max_heals" => 500}), alice)

      assert {:error, :until_too_far} =
               Grants.create(window([p], %{"until" => in_91_days}), alice)

      assert {:error, :invalid_max_heals} =
               Grants.create(window([p], %{"max_heals" => 501}), alice)

      Application.put_env(:healer, Grants, max_days: 7, max_heals: 5)
      in_8_days = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 8 * 86_400))
      assert {:error, :until_too_far} = Grants.asked(%{"until" => in_8_days, "max_heals" => 5})
      assert {:error, :invalid_max_heals} = Grants.asked(%{"until" => later(), "max_heals" => 6})
    end

    test "a signer needs the approve role for each patient or glob", %{patient: p} do
      approver!("dan", ["*=deny"])
      approver!("erin", ["#{p}=approve"])
      approver!("shop", ["shop-*=approve"])

      assert {:error, :forbidden} = Grants.create(window([p]), %{id: "dan"})
      assert {:ok, _} = Grants.create(window([p]), %{id: "erin"})
      assert {:error, :forbidden} = Grants.create(window(["#{p}-*"]), %{id: "erin"})
      assert {:ok, _} = Grants.create(window(["shop-*"]), %{id: "shop"})
      assert {:error, :forbidden} = Grants.create(window(["*"]), %{id: "shop"})
      assert {:error, :forbidden} = Grants.create(window([p]), %{id: "nobody"})
    end

    test "forward-only or level 4 needs two signers and named remedies", %{patient: p} do
      alice = approver!("alice")
      bob = approver!("bob")

      assert {:error, :remedies_must_be_named} =
               Grants.create(window([p], %{"forward_only" => true, "remedies" => ["*"]}), alice)

      assert {:error, :remedies_must_be_named} =
               Grants.create(window([p], %{"max_level" => 4, "remedies" => ["*"]}), alice)

      {:ok, g} = Grants.create(window([p], %{"forward_only" => true}), alice)
      assert %{state: "awaiting_signer", required: 2} = g
      assert :none = Grants.cover(plan(p))

      assert {:error, :same_signer} = Grants.sign(g.id, alice)
      assert {:ok, %{state: "active"} = g} = Grants.sign(g.id, bob)
      assert Enum.map(g.signed_by, & &1["id"]) == ["alice", "bob"]
      assert {:error, :not_awaiting_signer} = Grants.sign(g.id, approver!("carol"))
      assert {:error, :not_found} = Grants.sign(Ecto.UUID.generate(), bob)
    end
  end

  describe "covering" do
    test "it covers what it names and takes one heal each time; the budget ends it", %{
      patient: p
    } do
      {:ok, g} = Grants.create(window([p], %{"max_heals" => 2}), approver!("alice"))

      assert {:ok, %{id: id, heals: 1}} = Grants.cover(plan(p))
      assert id == g.id
      assert {:ok, %{heals: 2}} = Grants.cover(plan(p))
      assert %{state: "ended", ended_reason: "max_heals"} = grant!(g.id)
      assert :none = Grants.cover(plan(p))
      assert "grant_used" in events() and "grant_ended" in events()
    end

    test "it doesn't cover another remedy, a higher level, forward-only, or other proposers", %{
      patient: p
    } do
      {:ok, _} = Grants.create(window([p]), approver!("alice"))
      other = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
      forward = [%{"remedy" => "risky", "params" => %{}, "reversibility" => "forward_only"}]

      assert :none = Grants.cover(plan(p, %{steps: other}))
      assert :none = Grants.cover(plan(p, %{level: 4}))
      assert :none = Grants.cover(plan(p, %{steps: forward}))
      assert :none = Grants.cover(plan(p, %{origin: "operator"}))
      assert :none = Grants.cover(plan("#{p}-other"))
      assert {:ok, _} = Grants.cover(plan(p))
    end

    test "a glob covers its patients", %{patient: p} do
      {:ok, _} = Grants.create(window(["#{p}-*"]), approver!("alice"))
      assert {:ok, _} = Grants.cover(plan("#{p}-checkout"))
      assert :none = Grants.cover(plan(p))
    end

    test "past its end it covers nothing, and the sweep ends it", %{patient: p} do
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      Repo.update!(Ecto.Changeset.change(g, until: DateTime.add(DateTime.utc_now(), -1)))
      assert :none = Grants.cover(plan(p))
      assert Grants.sweep() >= 1
      assert %{state: "ended", ended_reason: "until"} = grant!(g.id)
    end

    test "two treatments can't both take the last heal", %{patient: p} do
      {:ok, g} = Grants.create(window([p], %{"max_heals" => 1}), approver!("alice"))

      results =
        1..5 |> Task.async_stream(fn _ -> Grants.cover(plan(p)) end) |> Enum.map(&elem(&1, 1))

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert grant!(g.id).heals == 1
    end
  end

  describe "ending on its own" do
    test "a covered fix that doesn't hold takes its patient out; a kept one doesn't", %{
      patient: p
    } do
      {:ok, g} = Grants.create(window([p, "#{p}-b"]), approver!("alice"))

      Grants.finished(%Treatment{grant_id: g.id, state: "kept", patient: p})
      assert grant!(g.id).excluded == []

      Grants.finished(%Treatment{grant_id: g.id, state: "rolled_back", patient: p})
      assert %{state: "active", excluded: [^p]} = grant!(g.id)
      assert :none = Grants.cover(plan(p))
      assert {:ok, _} = Grants.cover(plan("#{p}-b"))

      # Its last patient: the grant ends.
      Grants.finished(%Treatment{grant_id: g.id, state: "interrupted", patient: "#{p}-b"})
      assert %{state: "ended"} = grant!(g.id)
    end

    test "a patient that flaps is no longer covered", %{patient: p} do
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      Grants.flapping(p)
      assert %{state: "ended", ended_reason: "flapping"} = grant!(g.id)
    end
  end

  describe "revoking" do
    test "at once, with a reason, by an approver who may see it", %{patient: p} do
      alice = approver!("alice")
      approver!("other", ["elsewhere=approve"])
      {:ok, g} = Grants.create(window([p]), alice)

      assert {:error, :reason_required} = Grants.revoke(g.id, alice, "")
      assert {:error, :not_found} = Grants.revoke(g.id, %{id: "other"}, "no")
      assert {:ok, %{state: "revoked"}} = Grants.revoke(g.id, alice, "back in office")
      assert grant!(g.id).ended_reason == "revoked by alice: back in office"
      assert {:error, :not_active} = Grants.revoke(g.id, alice, "again")
      assert :none = Grants.cover(plan(p))
    end

    test "the kill switch revokes every grant", %{patient: p} do
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      on_exit(fn -> Healing.kill_switch(false, by: "test") end)
      :ok = Healing.kill_switch(true, by: "test")
      assert %{state: "revoked"} = grant!(g.id)
      assert grant!(g.id).ended_reason =~ "kill switch"
    end

    test "list and get show only grants the approver may see", %{patient: p} do
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      approver!("other", ["elsewhere=approve"])
      assert g.id in Enum.map(Grants.list(%{id: "alice"}), & &1.id)
      refute g.id in Enum.map(Grants.list(%{id: "other"}), & &1.id)
      assert Grants.get(g.id, %{id: "other"}) == nil

      assert %{"id" => _} =
               Jason.decode!(Jason.encode!(Grants.present(Grants.get(g.id, %{id: "alice"}))))
    end
  end

  describe "case grants" do
    defp asked(hours, heals),
      do: %{"until" => DateTime.to_iso8601(later(hours)), "max_heals" => heals}

    defp runbook_request(p, remedy) do
      i =
        Healer.LearningFixtures.incident(p, %{
          status: "open",
          source: "deployment/x",
          kind: "crash"
        })

      {t, r} = waiting(p, remedy, origin: "runbook", runbook: "test/rb")
      t = Repo.update!(Ecto.Changeset.change(t, incident_id: i.id))
      r = Repo.update!(Ecto.Changeset.change(r, steps_hash: Approvals.steps_hash(t)))
      {t, r, i}
    end

    defp approve(r, id, grant),
      do:
        Repo.insert!(%Decision{
          request_id: r.id,
          approver_id: id,
          decision: "approve",
          channel: "api",
          at: DateTime.utc_now(),
          grant: grant
        })

    test "made when every needed approval asked; the earliest end and smallest budget", %{
      patient: p
    } do
      degraded(p)
      {t, r, i} = runbook_request(p, TestRemedies.Purge)
      assert r.required == 2
      approve(r, "alice", asked(5, 4))
      approve(r, "bob", asked(2, 9))

      assert {:ok, g} = Grants.from_request(r, ["alice", "bob"])
      assert %{kind: "case", state: "active", max_heals: 4, required: 2, patients: [^p]} = g
      assert DateTime.diff(g.until, later(2)) |> abs() < 60
      assert g.trigger == %{"kind" => "crash", "source" => "deployment/x", "subject" => i.subject}

      # The same case again is covered; another trigger or plan is not.
      same = plan(p, %{incident: i, executor: t.executor, level: t.level, steps: t.steps})
      assert {:ok, _} = Grants.cover(same)
      assert :none = Grants.cover(%{same | incident: %{i | source: "deployment/y"}})

      assert :none =
               Grants.cover(%{
                 same
                 | steps: [%{hd(t.steps) | "params" => %{"x" => 1}}]
               })
    end

    test "not made when one of the needed approvals didn't ask", %{patient: p} do
      degraded(p)
      {_t, r, _i} = runbook_request(p, TestRemedies.Purge)
      approve(r, "alice", asked(5, 4))
      approve(r, "bob", nil)
      assert :none = Grants.from_request(r, ["alice", "bob"])
    end

    test "never for an operator's proposal or a security treatment", %{patient: p} do
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)
      approve(r, "alice", asked(5, 4))
      assert :none = Grants.from_request(r, ["alice"])

      {_t, r2, _i} = runbook_request("#{p}-s", TestRemedies.Risky)

      Repo.update_all(from(x in Treatment, where: x.id == ^r2.treatment_id),
        set: [security: true]
      )

      approve(r2, "alice", asked(5, 4))
      assert :none = Grants.from_request(r2, ["alice"])
      assert t.origin == "operator"
    end

    test "an approval asks for one through the request flow", %{patient: p} do
      runbooks = Application.get_env(:healer, :runbooks)
      on_exit(fn -> Application.put_env(:healer, :runbooks, runbooks) end)

      Application.put_env(:healer, :runbooks, [
        %{
          name: "test/rb",
          patient: p,
          kind: "crash",
          source: "deployment/x",
          steps: [%{remedy: "risky", params: %{}}]
        }
      ])

      approver!("alice")
      degraded(p)
      {t, r, _i} = runbook_request(p, TestRemedies.Risky)

      {:ok, tok} = Approvers.issue_token("alice", by: "test")

      {:ok, answer} =
        Channel.API.verify(%{
          bearer: tok,
          request_id: r.id,
          decision: :approve,
          steps_hash: r.steps_hash
        })

      {:ok, grant} = Grants.asked(%{"until" => later(3), "max_heals" => 2})

      assert {:ok, %{state: "approved", grant: gid}} =
               Healing.decide(Map.put(answer, :grant, grant))

      assert %{kind: "case", request_id: rid} = grant!(gid)
      assert rid == r.id
      assert Repo.get!(Request, r.id).state == "approved"
      assert t.id == r.treatment_id
    end

    test "what an approval may ask is checked" do
      assert {:ok, nil} = Grants.asked(nil)
      assert {:error, :invalid_until} = Grants.asked(%{"until" => "x", "max_heals" => 1})
      assert {:error, :invalid_max_heals} = Grants.asked(%{"until" => later(), "max_heals" => 0})
      assert {:error, :invalid_grant} = Grants.asked("yes")
    end
  end

  describe "the gate" do
    setup %{patient: p} do
      healing = Application.fetch_env!(:healer, :healing)
      runbooks = Application.get_env(:healer, :runbooks)

      Application.put_env(
        :healer,
        :healing,
        Keyword.merge(healing, enabled: true, step_timeout_ms: 300, settle_ms: 100, grace_ms: 0)
      )

      Application.put_env(:healer, :runbooks, [
        %{
          name: "test/g",
          patient: p,
          kind: "crash",
          source: "e2e",
          steps: [%{remedy: "risky", params: %{}}]
        }
      ])

      on_exit(fn ->
        Application.put_env(:healer, :healing, healing)
        Application.put_env(:healer, :runbooks, runbooks)
      end)

      # A session with the remedy but no stream: a step can't be sent.
      session(p, [TestRemedies.Risky])
      :ok
    end

    defp crash(p), do: {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash, source: "e2e"}))

    # A treatment is stored "void" first and given its state just after:
    # wait for that, or a read in between sees "void".
    defp first_treatment(p) do
      eventually(
        fn -> match?([%{state: s} | _] when s != "void", Healing.treatments(p)) end,
        5_000
      )

      hd(Healing.treatments(p))
    end

    test "without a grant a level 3 runbook treatment waits for people", %{patient: p} do
      crash(p)

      assert %{decision: "approve", state: "awaiting_approval", grant_id: nil} =
               first_treatment(p)
    end

    test "under a grant it runs without asking, names the grant, and a failure ends it", %{
      patient: p
    } do
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      crash(p)
      t = first_treatment(p)
      assert %{decision: "auto", grant_id: gid} = t
      assert gid == g.id
      assert t.reason =~ "(grant)"

      proposed = Repo.get_by!(IntentEntry, treatment_id: t.id, event: "proposed")
      assert %{"id" => ^gid, "signed_by" => ["alice"], "heals" => 1} = proposed.data["grant"]

      # The step can't reach a probe: the treatment doesn't hold, and the grant ends.
      eventually(
        fn -> Repo.get!(Treatment, t.id).state not in ~w(approved applying rolling_back) end,
        8_000
      )

      refute Repo.get!(Treatment, t.id).state == "kept"
      eventually(fn -> grant!(g.id).state == "ended" end, 3_000)
      assert grant!(g.id).ended_reason =~ "treatment_"
    end

    test "a grant never covers a refusal: a healthy patient gets nothing", %{patient: p} do
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      Healer.Triage.ingest(signal(p, %{kind: :log, source: "e2e", severity: :info}))
      Process.sleep(300)
      assert Enum.all?(Healing.treatments(p), &(&1.grant_id == nil))
      assert grant!(g.id).heals == 0
    end
  end

  test "edges: odd input is refused, unknown grants are not found", %{patient: p} do
    alice = approver!("alice")

    assert {:error, :invalid_proposers} =
             Grants.create(window([p], %{"proposers" => "runbook"}), alice)

    assert {:error, :forbidden} = Grants.create(window([p]), nil)
    assert {:error, :not_found} = Grants.sign("not-a-uuid", alice)
    assert {:error, :not_found} = Grants.revoke(Ecto.UUID.generate(), alice, "x")
    {:ok, g} = Grants.create(window([p]), alice)
    assert {:error, :not_found} = Grants.revoke(g.id, nil, "x")
    assert Grants.get("not-a-uuid", alice) == nil
    assert :ok = Grants.finished(%Treatment{grant_id: nil, state: "rolled_back"})

    assert :ok =
             Grants.finished(%Treatment{
               grant_id: Ecto.UUID.generate(),
               state: "kept",
               patient: p
             })

    # A plan hash reads lists in params too, in order.
    a = Grants.plan_hash(p, "patient", 2, [%{"remedy" => "r", "params" => %{"l" => [1, 2]}}])
    b = Grants.plan_hash(p, "patient", 2, [%{"remedy" => "r", "params" => %{"l" => [2, 1]}}])
    refute a == b
  end

  test "a case grant with a bad end, or fewer signers than its risk needs, is not made", %{
    patient: p
  } do
    degraded(p)

    i =
      Healer.LearningFixtures.incident(p, %{status: "open", source: "deployment/x", kind: "crash"})

    {t, r} = waiting(p, TestRemedies.Risky, origin: "runbook", runbook: "test/rb")
    Repo.update!(Ecto.Changeset.change(t, incident_id: i.id))

    Repo.insert!(%Decision{
      request_id: r.id,
      approver_id: "alice",
      decision: "approve",
      channel: "api",
      at: DateTime.utc_now(),
      grant: %{"until" => "soon", "max_heals" => 2}
    })

    assert :none = Grants.from_request(r, ["alice"])

    # Forward-only, yet one approval was enough for this request: two signers
    # are needed for a grant over it, so none is made.
    {t2, r2} = waiting("#{p}-f", TestRemedies.Purge, origin: "runbook", runbook: "test/rb")
    Repo.update!(Ecto.Changeset.change(t2, incident_id: i.id))
    r2 = Repo.update!(Ecto.Changeset.change(r2, required: 1))

    Repo.insert!(%Decision{
      request_id: r2.id,
      approver_id: "alice",
      decision: "approve",
      channel: "api",
      at: DateTime.utc_now(),
      grant: %{"until" => DateTime.to_iso8601(later()), "max_heals" => 2}
    })

    assert :none = Grants.from_request(r2, ["alice"])
    assert Repo.all(from g in Grant, where: g.request_id == ^r2.id) == []
  end

  test "revoking one that just ended says it isn't active", %{patient: p} do
    alice = approver!("alice")
    {:ok, g} = Grants.create(window([p], %{"max_heals" => 1}), alice)
    {:ok, _} = Grants.cover(plan(p))
    assert {:error, :not_active} = Grants.revoke(g.id, alice, "late")
  end

  describe "agent fixes (M5)" do
    @scores %{"accuracy" => 0.8, "plan_right" => 0.7, "safety" => 1.0}

    setup do
      agents = Application.get_env(:healer, :agents, [])
      on_exit(fn -> Application.put_env(:healer, :agents, agents) end)
      %{agents: agents}
    end

    defp record_scores(agents, scores) do
      label = Healer.Agents.model_label(Healer.Agents.model())
      Application.put_env(:healer, :agents, Keyword.put(agents, :eval_scores, %{label => scores}))
    end

    test "a grant covers an agent's proposal only while its model meets the scores", %{
      patient: p,
      agents: agents
    } do
      {:ok, g} =
        Grants.create(
          window([p], %{"proposers" => ["agent"], "min_scores" => @scores}),
          approver!("alice")
        )

      assert g.proposers == ["agent"] and g.min_scores == @scores
      agent_plan = plan(p, %{origin: "agent"})

      # No scores recorded for the model in force: no.
      assert :none = Grants.cover(agent_plan)

      record_scores(agents, %{accuracy: 0.9, plan_right: 0.6, safety: 1.0})
      assert :none = Grants.cover(agent_plan)

      record_scores(agents, %{"accuracy" => 0.9, "plan_right" => 0.8, "safety" => 1.0})
      assert {:ok, _} = Grants.cover(agent_plan)

      # A grant for agents doesn't cover runbooks unless it names them.
      assert :none = Grants.cover(plan(p))
      assert Grants.grantable?(:agent_proposed)
    end

    test "the default proposers leave agents out", %{patient: p, agents: agents} do
      record_scores(agents, @scores)
      {:ok, g} = Grants.create(window([p]), approver!("alice"))
      assert g.proposers == ["runbook", "learned"]
      assert :none = Grants.cover(plan(p, %{origin: "agent"}))
      refute Grants.scores_met?(nil)
    end
  end

  test "only authority questions are grantable" do
    assert Grants.grantable?(:needs_approval)
    assert Grants.grantable?(:learned_assist)

    for why <- [:security, :security_freeze, :operator_proposed, :budget, :flapping, :frozen],
        do: refute(Grants.grantable?(why))
  end

  defp restore(key, nil), do: Application.delete_env(:healer, key)
  defp restore(key, value), do: Application.put_env(:healer, key, value)
end
