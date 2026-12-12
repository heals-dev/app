defmodule Healer.ApprovalsTest do
  @moduledoc """
  Approval requests and the rules every channel shares: who may approve, how
  many, the exact steps, expiry, void, bounds, and the audit trail.
  """
  use Healer.DataCase, async: false

  import Ecto.Query
  import Healer.ApprovalFixtures

  alias Healer.Approvals
  alias Healer.Approvals.{Approvers, Channel, Request, Webhook}
  alias Healer.Healing
  alias Healer.Healing.{Health, IntentEntry, IntentLog, Treatment}
  alias Healer.Learning.{Library, Runbook}
  alias Healer.ProbeLink.Session
  alias Healer.TestRemedies
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log

  setup do
    approvals = Application.get_env(:healer, :approvals)
    runbooks = Application.get_env(:healer, :runbooks)
    healing = Application.fetch_env!(:healer, :healing)

    on_exit(fn ->
      Application.put_env(:healer, :approvals, approvals)
      Application.put_env(:healer, :runbooks, runbooks)
      Application.put_env(:healer, :healing, healing)
      :persistent_term.erase({Webhook, :webhooks})
    end)

    :ok
  end

  defp put_approvals(kv),
    do:
      Application.put_env(
        :healer,
        :approvals,
        Keyword.merge(Application.get_env(:healer, :approvals), kv)
      )

  defp events(id), do: id |> IntentLog.for_treatment() |> Enum.map(& &1.event)
  defp state(t), do: Repo.get!(Treatment, t.id).state
  defp req(r), do: Repo.get!(Request, r.id)

  describe "requirement/3" do
    test "one approver for reversible, two for forward-only and level 4" do
      assert {1, 1_800_000} = Approvals.requirement("p", 3, true)
      assert {2, _} = Approvals.requirement("p", 3, false)
      assert {2, _} = Approvals.requirement("p", 4, true)
      assert {1, _} = Approvals.requirement("p", 2, true)
    end

    test "per patient glob, clamped to 1..5" do
      put_approvals(
        required: [reversible: 0],
        patients: [
          {"pay/*", [required: [reversible: 3, forward_only: 9], expiry_ms: 60_000]},
          {"*", [expiry_ms: 10]}
        ]
      )

      assert {3, 60_000} = Approvals.requirement("pay", 3, true)
      assert {5, 60_000} = Approvals.requirement("pay/prod", 3, false)
      assert {1, 1_000} = Approvals.requirement("other", 3, true)
    end
  end

  test "the steps hash covers the treatment, its steps and their params, in any key order" do
    t = %Treatment{
      id: Ecto.UUID.generate(),
      patient: "p",
      executor: "patient",
      level: 3,
      steps: [%{"remedy" => "r", "params" => %{"a" => 1, "b" => %{"y" => 2, "x" => [1]}}}]
    }

    h = Approvals.steps_hash(t)
    assert h =~ ~r/\A[0-9a-f]{96}\z/

    reordered = %{
      t
      | steps: [%{"remedy" => "r", "params" => %{"b" => %{"x" => [1], "y" => 2}, "a" => 1}}]
    }

    assert Approvals.steps_hash(reordered) == h

    for other <- [
          %{t | id: Ecto.UUID.generate()},
          %{t | patient: "q"},
          %{t | level: 4},
          %{t | executor: "probe:k8s"},
          %{t | steps: [%{"remedy" => "r", "params" => %{"a" => 2}}]}
        ],
        do: refute(Approvals.steps_hash(other) == h)
  end

  describe "deciding" do
    test "a reversible level 3 treatment starts after one approval", %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)

      assert r.required == 1 and r.state == "pending"
      assert "approval_requested" in events(t.id)

      assert :ok = Healing.approve(t.id, by: "alice")
      assert req(r).state == "approved"
      assert state(t) in ~w(approved applying verifying rolling_back rolled_back)

      evs = events(t.id)
      assert Enum.find_index(evs, &(&1 == "approval")) < Enum.find_index(evs, &(&1 == "approved"))

      assert Enum.find_index(evs, &(&1 == "approved")) <
               Enum.find_index(evs, &(&1 == "apply_intent"))

      approved = Repo.get_by!(IntentEntry, treatment_id: t.id, event: "approved")
      assert approved.data["approvers"] == ["alice"]
      assert approved.data["steps_hash"] == r.steps_hash
      assert :ok = IntentLog.verify()
    end

    test "forward-only needs two distinct approvers; nobody counts twice", %{patient: p} do
      approver!("alice")
      approver!("bob")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Purge)
      assert r.required == 2

      assert {:waiting, 1} = Healing.approve(t.id, by: "alice")
      assert {:error, :already_decided} = Healing.approve(t.id, by: "alice")
      assert state(t) == "awaiting_approval"
      assert :ok = Healing.approve(t.id, by: "bob")
      assert req(r).state == "approved"

      assert %{
               "remaining" => 0,
               "decisions" => [%{"approver" => "alice"}, %{"approver" => "bob"}]
             } =
               Approvals.present(req(r))
    end

    test "an approval stops counting once its approver is revoked, disabled or loses the role",
         %{patient: p} do
      for id <- ~w(alice bob carol), do: approver!(id)

      for {change, i} <-
            Enum.with_index([
              fn -> :ok = Approvers.revoke("alice", by: "test") end,
              fn -> :ok = Approvers.disable("alice", by: "test") end,
              fn ->
                {:ok, _} = Approvers.save("alice", by: "test", name: "alice", roles: ["*=deny"])
              end
            ]) do
        approver!("alice")
        p = "#{p}-#{i}"
        degraded(p)
        {t, r} = waiting(p, TestRemedies.Purge)
        assert r.required == 2
        assert {:waiting, 1} = Healing.approve(t.id, by: "alice")
        change.()
        assert {:waiting, 1} = Healing.approve(t.id, by: "bob")
        assert state(t) == "awaiting_approval"
        assert %{"remaining" => 1} = Approvals.present(req(r))
        assert :ok = Healing.approve(t.id, by: "carol")
        assert req(r).state == "approved"
        approved = Repo.get_by!(IntentEntry, treatment_id: t.id, event: "approved")
        assert approved.data["approvers"] == ["bob", "carol"]
      end
    end

    test "an approval from before a revocation, or with a token replaced since, no longer counts",
         %{patient: p} do
      for id <- ~w(alice bob carol), do: approver!(id)

      # Revoked, then saved again: alice's earlier approval stays void.
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Purge)
      assert {:waiting, 1} = Healing.approve(t.id, by: "alice")
      :ok = Approvers.revoke("alice", by: "test")
      approver!("alice")
      assert %{"remaining" => 2} = Approvals.present(req(r))
      assert {:waiting, 1} = Healing.approve(t.id, by: "bob")
      assert state(t) == "awaiting_approval"

      # An approval given with a personal token counts while that token is
      # carol's; once a new one replaces it, it no longer does.
      p2 = p <> "-2"
      degraded(p2)
      {t2, r2} = waiting(p2, TestRemedies.Purge)
      {:ok, tok} = Approvers.issue_token("carol", by: "test")

      {:ok, answer} =
        Channel.API.verify(%{
          bearer: tok,
          request_id: r2.id,
          decision: :approve,
          steps_hash: r2.steps_hash
        })

      assert {:ok, %{state: "pending", remaining: 1}} = Healing.decide(answer)
      assert %{"remaining" => 1} = Approvals.present(req(r2))
      {:ok, _} = Approvers.issue_token("carol", by: "test")
      assert %{"remaining" => 2} = Approvals.present(req(r2))
      assert {:waiting, 1} = Healing.approve(t2.id, by: "bob")
      assert state(t2) == "awaiting_approval"
    end

    test "an approver who approved may still deny, which ends the request", %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Purge)
      assert {:waiting, 1} = Healing.approve(t.id, by: "alice")
      assert {:error, :already_decided} = Healing.approve(t.id, by: "alice")
      assert :ok = Healing.deny(t.id, by: "alice", reason: "not me")
      assert req(r).state == "denied"
      assert state(t) == "denied"

      assert %{"decisions" => [%{"decision" => "approve"}, %{"decision" => "deny"}]} =
               Approvals.present(req(r))
    end

    test "a denial's reason of up to 500 bytes is kept", %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)
      reason = String.duplicate("r", 480)
      assert :ok = Healing.deny(t.id, by: "alice", reason: reason)
      assert [%{reason: ^reason}] = Approvals.decisions(req(r))
      assert state(t) == "denied"
    end

    test "level 4 needs two", %{patient: p} do
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.BumpHigh)
      assert r.required == 2
    end

    test "the proposer can't approve their own proposal", %{patient: p} do
      approver!("alice")
      approver!("bob")
      degraded(p)
      {t, _r} = waiting(p, TestRemedies.Risky, proposed_by: "alice")

      assert {:error, :self_approval} = Healing.approve(t.id, by: "alice")
      refute "approval" in events(t.id)
      assert :ok = Healing.approve(t.id, by: "bob")
    end

    test "roles: approve needs approve for the patient; deny-only may deny", %{patient: p} do
      approver!("other", ["elsewhere/*=approve"])
      approver!("dan", ["*=deny"])
      approver!("erin", ["#{p}/*=approve"])
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)

      assert {:error, :forbidden} = Healing.approve(t.id, by: "other")
      assert {:error, :forbidden} = Healing.deny(t.id, by: "other", reason: "no")
      assert {:error, :forbidden} = Healing.approve(t.id, by: "dan")
      assert {:error, :unknown_approver} = Healing.approve(t.id, by: "nobody")
      assert {:error, :invalid_by} = Healing.approve(t.id, [])
      assert {:error, :reason_required} = Healing.deny(t.id, by: "dan", reason: " ")
      assert :ok = Healing.deny(t.id, by: "dan", reason: "not now")

      assert %{state: "denied", reason: "denied by dan: not now"} = req(r)
      assert %{state: "denied", reason: "denied by dan: not now"} = Repo.get!(Treatment, t.id)
      assert {:error, {:not_awaiting, "denied"}} = Healing.approve(t.id, by: "erin")
      assert "approval_denied" in events(t.id)
    end

    test "an approval names the exact steps it saw", %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)

      assert {:error, :stale_steps} =
               Healing.approve(t.id, by: "alice", steps_hash: String.duplicate("0", 96))

      assert :ok = Healing.approve(t.id, by: "alice", steps_hash: r.steps_hash)
    end

    test "a changed plan voids the request; the patient gets a fresh proposal later",
         %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)

      t
      |> Ecto.Changeset.change(
        steps: [%{"remedy" => "risky", "params" => %{"x" => 1}, "reversibility" => "reversible"}]
      )
      |> Repo.update!()

      assert {:error, :void} = Healing.approve(t.id, by: "alice")
      assert %{state: "void", reason: "the steps changed"} = req(r)
      assert state(t) == "void"
      assert "approval_void" in events(t.id)
    end

    test "a runbook that changed or is gone voids its pending requests", %{patient: p} do
      i = Healer.LearningFixtures.incident(p, %{status: "open", source: "src"})

      rb = %{
        name: "test/rb-#{p}",
        patient: p,
        kind: "crash",
        source: "src",
        steps: [%{remedy: "risky", params: %{"n" => "{{source}}"}}]
      }

      Application.put_env(:healer, :runbooks, [rb])
      degraded(p)

      {t, r} =
        waiting(p, TestRemedies.Risky,
          origin: "runbook",
          runbook: rb.name,
          params: %{"n" => "src"}
        )

      Repo.update!(Ecto.Changeset.change(t, incident_id: i.id))
      t = Repo.get!(Treatment, t.id)
      r = Repo.update!(Ecto.Changeset.change(r, steps_hash: Approvals.steps_hash(t)))

      # Unchanged: the sweep leaves it.
      Approvals.sweep()
      assert req(r).state == "pending"

      Application.put_env(:healer, :runbooks, [
        %{rb | steps: [%{remedy: "risky", params: %{"n" => "other"}}]}
      ])

      Approvals.sweep()
      assert %{state: "void", reason: "runbook " <> _} = req(r)
      assert state(t) == "void"

      # Gone.
      {t2, r2} = waiting(p, TestRemedies.Risky, origin: "runbook", runbook: "test/none")
      assert Approvals.changed(r2, t2) == "runbook test/none is gone"
    end

    test "the final approval reads a learned runbook's state from the database, not the cache",
         %{patient: p} do
      learning = Application.get_env(:healer, :learning)
      on_exit(fn -> Application.put_env(:healer, :learning, learning) end)
      Application.put_env(:healer, :learning, Keyword.put(learning, :cache_ms, 60_000))

      approver!("alice")
      i = Healer.LearningFixtures.incident(p, %{status: "open", source: "src"})

      rb =
        Repo.insert!(%Runbook{
          name: "learned/#{p}/rb",
          patient: p,
          kind: "crash",
          source: "src",
          steps: [%{"remedy" => "risky", "params" => %{"n" => "src"}}],
          executor: "patient",
          senders: ["patient"],
          origin: "learned",
          state: "assist",
          state_changed_at: DateTime.utc_now()
        })

      Library.invalidate()
      degraded(p)

      {t, r} =
        waiting(p, TestRemedies.Risky,
          origin: "runbook",
          runbook: rb.name,
          params: %{"n" => "src"}
        )

      Repo.update!(Ecto.Changeset.change(t, incident_id: i.id))
      t = Repo.get!(Treatment, t.id)
      r = Repo.update!(Ecto.Changeset.change(r, steps_hash: Approvals.steps_hash(t)))
      assert Approvals.changed(r, t) == nil

      # Retired from another process (mix healer.learning): the cache still
      # holds it.
      Repo.update_all(from(x in Runbook, where: x.id == ^rb.id),
        set: [state: "retired"]
      )

      assert [%{state: "assist"}] = Library.active()
      assert {:error, :void} = Healing.approve(t.id, by: "alice")
      assert %{state: "void", reason: "runbook " <> _} = req(r)
      assert state(t) == "void"
    end

    test "a crash in another namespace of the patient doesn't void a pending request",
         %{patient: p} do
      crash = fn ns ->
        s = Healer.DataCase.signal(p, %{source: "deployment/api", data: %{"namespace" => ns}})
        {:ok, id} = Healer.Triage.ingest(s, "probe:k8s")
        id
      end

      id = crash.("shop-a")

      rb = %{
        name: "test/ns-#{p}",
        patient: p,
        kind: "crash",
        executor: "probe:k8s",
        steps: [%{remedy: "risky", params: %{"n" => "{{namespace}}"}}]
      }

      Application.put_env(:healer, :runbooks, [rb])
      degraded(p)

      {t, r} =
        waiting(p, TestRemedies.Risky,
          origin: "runbook",
          runbook: rb.name,
          executor: "probe:k8s",
          params: %{"n" => "shop-a"}
        )

      t = Repo.update!(Ecto.Changeset.change(t, incident_id: id, namespace: "shop-a"))
      r = Repo.update!(Ecto.Changeset.change(r, steps_hash: Approvals.steps_hash(t)))

      Approvals.sweep()
      assert req(r).state == "pending"

      # The newest signal now comes from shop-b: the plan for shop-a stands.
      ^id = crash.("shop-b")
      assert Approvals.changed(r, t) == nil
      Approvals.sweep()
      assert req(r).state == "pending"

      # A runbook that now fills the param otherwise is still a change.
      Application.put_env(:healer, :runbooks, [
        %{rb | steps: [%{remedy: "risky", params: %{"n" => "x-{{namespace}}"}}]}
      ])

      Approvals.sweep()
      assert %{state: "void", reason: "runbook " <> _} = req(r)
    end

    test "nothing applies because nobody answered", %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      Repo.update!(Ecto.Changeset.change(r, expires_at: past))

      assert {:error, :expired} = Healing.approve(t.id, by: "alice")
      assert req(r).state == "expired"
      assert state(t) == "expired"

      {t2, r2} = waiting(p, TestRemedies.Risky)
      Repo.update!(Ecto.Changeset.change(r2, expires_at: past))
      Approvals.sweep()
      assert req(r2).state == "expired"
      assert state(t2) == "expired"
      assert "approval_expired" in events(t2.id)
      refute "approved" in events(t2.id)
    end

    test "requests are bounded per patient and in total", %{patient: p} do
      put_approvals(max_pending_per_patient: 2)
      degraded(p)
      {_, _} = waiting(p, TestRemedies.Risky)
      {_, _} = waiting(p, TestRemedies.Risky)
      {t, nil} = waiting(p, TestRemedies.Risky, open: false)
      assert {:error, :full} = Approvals.ensure(t)
      assert %{state: "denied", reason: "approval_queue_full"} = Repo.get!(Treatment, t.id)

      put_approvals(max_pending_per_patient: 20, max_pending_total: 2)
      {t2, nil} = waiting(p <> "-b", TestRemedies.Risky, open: false)
      assert {:error, :full} = Approvals.ensure(t2)
    end

    test "the per-patient bound is kept per executor: the app can't fill the operator probe's room",
         %{patient: p} do
      put_approvals(max_pending_per_patient: 2)
      degraded(p)
      {_, _} = waiting(p, TestRemedies.Risky)
      {_, _} = waiting(p, TestRemedies.Risky)
      {t, nil} = waiting(p, TestRemedies.Risky, open: false)
      assert {:error, :full} = Approvals.ensure(t)

      {t2, nil} = waiting(p, TestRemedies.Risky, open: false, executor: "probe:k8s")
      assert {:ok, _} = Approvals.ensure(t2)
    end

    test "the per-patient bound keeps room for a person's proposal; the total bound still holds",
         %{patient: p} do
      put_approvals(max_pending_per_patient: 2)
      degraded(p)
      for _ <- 1..2, do: waiting(p, TestRemedies.Risky, origin: "runbook", runbook: "rb")
      {t, nil} = waiting(p, TestRemedies.Risky, origin: "runbook", runbook: "rb", open: false)
      assert {:error, :full} = Approvals.ensure(t)

      {t2, nil} = waiting(p, TestRemedies.Risky, open: false)
      assert {:ok, _} = Approvals.ensure(t2)

      put_approvals(max_pending_per_patient: 2, max_pending_total: 3)
      {t3, nil} = waiting(p, TestRemedies.Risky, open: false)
      assert {:error, :full} = Approvals.ensure(t3)
    end

    test "requests are bounded per principal: one sender can't fill the queue", %{patient: p} do
      put_approvals(max_pending_per_principal: 2)

      open = fn patient, principal ->
        {:ok, id} = Healer.Triage.ingest(signal(patient), principal)
        {t, nil} = waiting(patient, TestRemedies.Risky, open: false)
        Approvals.open(t, Healer.Incidents.get(id))
      end

      assert {:ok, %{principal: "probe:k8s"}} = open.("#{p}-1", "probe:k8s")
      assert {:ok, _} = open.("#{p}-1", "probe:k8s")
      assert {:error, :full} = open.("#{p}-1", "probe:k8s")
      # Others still have room, and the healer's own breaches count per patient.
      assert {:ok, _} = open.("#{p}-x", "probe:other")
      sender = Health.contract_sender()
      for i <- 4..6, do: assert({:ok, _} = open.("#{p}-#{i}", sender))
    end

    test "a principal's share is shared fairly between its patients, up to twice the share",
         %{patient: p} do
      put_approvals(max_pending_per_principal: 4)

      open = fn patient ->
        {:ok, id} = Healer.Triage.ingest(signal(patient), "probe:k8s")
        {t, nil} = waiting(patient, TestRemedies.Risky, open: false)
        Approvals.open(t, Healer.Incidents.get(id))
      end

      # Two patients behind one probe fill its share...
      for _ <- 1..2, patient <- ["#{p}-a", "#{p}-b"], do: assert({:ok, _} = open.(patient))
      assert {:error, :full} = open.("#{p}-a")

      # ...and another patient of that probe still gets its fair share
      # (as many as the others hold), and more patients theirs...
      assert {:ok, _} = open.("#{p}-c")
      assert {:ok, _} = open.("#{p}-c")
      assert {:error, :full} = open.("#{p}-c")
      assert {:ok, _} = open.("#{p}-d")
      assert {:ok, _} = open.("#{p}-e")

      # ...never past twice the share.
      assert {:error, :full} = open.("#{p}-f")
    end

    test "a patient's share is shared fairly between the senders charged", %{patient: p} do
      put_approvals(max_pending_per_patient: 2)

      open = fn principal, source ->
        {:ok, id} = Healer.Triage.ingest(signal(p, %{source: source}), principal)
        {t, nil} = waiting(p, TestRemedies.Risky, open: false, executor: "probe:k8s")
        t = Repo.update!(Ecto.Changeset.change(t, origin: "runbook", senders: ["probe:k8s"]))
        Approvals.open(t, Healer.Incidents.get(id))
      end

      # A token's distinct incidents fill the patient's share for the executor...
      assert {:ok, %{principal: "ingest:noisy"}} = open.("ingest:noisy", "S1")
      assert {:ok, _} = open.("ingest:noisy", "S2")
      assert {:error, :full} = open.("ingest:noisy", "S3")

      # ...and the operator probe's request for that executor still opens.
      assert {:ok, %{principal: "probe:k8s"}} = open.("probe:k8s", "K1")
    end

    test "a request is charged to the sender the runbook acts on, not the incident's opener",
         %{patient: p} do
      put_approvals(max_pending_per_principal: 1)

      # A token at its cap...
      {:ok, id0} = Healer.Triage.ingest(signal("#{p}-0"), "ingest:noisy")
      {t0, nil} = waiting("#{p}-0", TestRemedies.Risky, open: false)
      {:ok, %{principal: "ingest:noisy"}} = Approvals.open(t0, Healer.Incidents.get(id0))

      # ...opens the victim's incident first; the patient's own probe then
      # reports the same problem, and its runbook (senders: patient) acts.
      {:ok, id} = Healer.Triage.ingest(signal(p), "ingest:noisy")
      {:ok, ^id} = Healer.Triage.ingest(signal(p), "patient:" <> p)
      {t, nil} = waiting(p, TestRemedies.Risky, open: false)

      assert {:ok, %{principal: principal}} = Approvals.open(t, Healer.Incidents.get(id))
      assert principal == "patient:" <> p
    end

    test "a request is charged to an allowed sender with room, not an allowed opener at its cap",
         %{patient: p} do
      put_approvals(max_pending_per_principal: 1)

      # A token the runbook allows, past twice its cap...
      for i <- 0..1 do
        {:ok, id0} = Healer.Triage.ingest(signal("#{p}-#{i}"), "ingest:noisy")
        {t0, nil} = waiting("#{p}-#{i}", TestRemedies.Risky, open: false)
        {:ok, %{principal: "ingest:noisy"}} = Approvals.open(t0, Healer.Incidents.get(id0))
      end

      # ...opens the incident first, and the patient's own probe reports it too.
      {:ok, id} = Healer.Triage.ingest(signal(p), "ingest:noisy")
      {:ok, ^id} = Healer.Triage.ingest(signal(p), "patient:" <> p)
      {t, nil} = waiting(p, TestRemedies.Risky, open: false)
      t = Repo.update!(Ecto.Changeset.change(t, senders: ["ingest", "patient"]))

      assert {:ok, %{principal: principal}} = Approvals.open(t, Healer.Incidents.get(id))
      assert principal == "patient:" <> p

      # When every allowed sender of the incident is at its cap: refused.
      {t2, nil} = waiting(p, TestRemedies.Risky, open: false)
      t2 = Repo.update!(Ecto.Changeset.change(t2, senders: ["ingest", "patient"]))
      assert {:error, :full} = Approvals.open(t2, Healer.Incidents.get(id))
    end

    test "a contract breach is charged to the probe that will act", %{patient: p} do
      put_approvals(max_pending_per_principal: 2)
      link = Application.fetch_env!(:healer, :probe_link)
      on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)

      Application.put_env(
        :healer,
        :probe_link,
        Keyword.put(link, :multi_patient_probes, %{"k8s" => :any})
      )

      {:ok, d} = HealCore.Remedy.descriptor(TestRemedies.Risky)

      open = fn patient ->
        hello = %V1.Hello{
          probe_nonce: :crypto.strong_rand_bytes(16),
          patient: patient,
          probe_kind: "k8s",
          protocol_version: HealProtocol.version(),
          remedies: [Convert.descriptor_to_wire(d)]
        }

        {:cont, [%{body: {:welcome, w}}], _} =
          Session.handle(
            %V1.ProbeMessage{body: {:hello, hello}},
            Session.new(nil, {:probe, "k8s"})
          )

        {:ok, id} = Healer.Triage.ingest(signal(patient), Health.contract_sender())
        {t, nil} = waiting(patient, TestRemedies.Risky, open: false)
        t = Repo.update!(Ecto.Changeset.change(t, session_id: w.session_id, executor: "probe"))
        Approvals.open(t, Healer.Incidents.get(id))
      end

      assert {:ok, %{principal: "probe:k8s"}} = open.("#{p}-1")
      assert {:ok, _} = open.("#{p}-1")
      assert {:error, :full} = open.("#{p}-1")
    end

    test "a waiting treatment without a request gets one: by sweep or on approval",
         %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, nil} = waiting(p, TestRemedies.Risky, open: false)
      Approvals.sweep()
      assert %Request{state: "pending"} = Approvals.for_treatment(t.id)

      {t2, nil} = waiting(p, TestRemedies.Risky, open: false, state: "suggested")
      assert :ok = Healing.approve(t2.id, by: "alice")
      assert %Request{state: "approved"} = Approvals.for_treatment(t2.id)
      assert {:error, :not_waiting} = Approvals.open(Repo.get!(Treatment, t2.id), nil)
    end

    test "the policy gate's checks at the last approval leave earlier ones in place",
         %{patient: p} do
      approver!("alice")
      approver!("bob")
      {t, r} = waiting(p, TestRemedies.Purge)
      assert {:waiting, 1} = Healing.approve(t.id, by: "alice")
      # No failure: healthy, nothing to heal.
      assert {:error, {:policy, :verdict_healthy}} = Healing.approve(t.id, by: "bob")
      assert Approvals.remaining(req(r)) == 1

      # Sent again and again, the refusal is written once per approver and reason.
      for _ <- 1..5,
          do: assert({:error, {:policy, :verdict_healthy}} = Healing.approve(t.id, by: "bob"))

      assert Enum.count(events(t.id), &(&1 == "approval_refused")) == 1
      degraded(p)
      assert :ok = Healing.approve(t.id, by: "bob")
    end

    test "unknown requests and treatments", %{patient: p} do
      approver!("alice")
      assert {:error, :not_found} = Healing.approve("nope", by: "alice")
      assert nil == Approvals.get("nope")

      assert {:error, :not_found} =
               Healing.decide(%{
                 request_id: Ecto.UUID.generate(),
                 decision: :approve,
                 approver: Approvers.get("alice")
               })

      {_t, r} = waiting(p, TestRemedies.Risky)
      Repo.delete_all(Treatment)

      assert {:error, :not_found} =
               Healing.decide(%{
                 request_id: r.id,
                 decision: :approve,
                 approver: Approvers.get("alice")
               })
    end
  end

  test "pending lists only what the approver may see", %{patient: p} do
    degraded(p)
    {_, r} = waiting(p, TestRemedies.Risky)
    {_, r2} = waiting(p <> "-x", TestRemedies.Risky)
    mine = approver!("alice", ["#{p}=deny"])
    all = approver!("root", ["*=approve"])

    assert [%{id: id}] = Approvals.pending(mine)
    assert id == r.id
    assert length(Approvals.pending(all)) == 2
    assert [%{id: ^id}] = Approvals.pending(all, p)
    assert [] = Approvals.pending(mine, p <> "-x")
    assert r2.patient == p <> "-x"
  end

  test "pending takes each patient's requests in turn, and says how many were left out",
       %{patient: p} do
    # One patient's 205 older requests...
    old = DateTime.add(DateTime.utc_now(), -60, :second)

    Repo.insert_all(
      Healer.Approvals.Request,
      for i <- 1..205 do
        %{
          id: Ecto.UUID.generate(),
          treatment_id: Ecto.UUID.generate(),
          patient: p <> "-flood",
          steps_hash: "h",
          state: "pending",
          required: 1,
          expires_at: DateTime.add(old, 3600, :second),
          view: %{},
          inserted_at: DateTime.add(old, i, :millisecond),
          updated_at: old
        }
      end
    )

    # ...don't push another patient's newer one off the list.
    degraded(p)
    {_, r} = waiting(p, TestRemedies.Risky)
    all = approver!("root", ["*=approve"])

    assert {list, 206} = Approvals.pending_page(all)
    assert length(list) == 200
    assert r.id in Enum.map(list, & &1.id)
    assert List.last(list).id == r.id
    assert {[_], 1} = Approvals.pending_page(all, p)
    assert {[], 0} = Approvals.pending_page(approver!("alice", ["#{p}-x=deny"]))
  end

  test "a request shows what docs/18 lists, never signal data", %{patient: p} do
    i = Healer.LearningFixtures.incident(p, %{status: "open"})
    degraded(p)
    {t, _} = waiting(p, TestRemedies.Risky, open: false)
    {:ok, r} = Approvals.open(t, i, %{})
    view = Approvals.present(r)

    assert %{"id" => _, "steps_hash" => _, "required" => 1, "remaining" => 1, "expires_at" => _} =
             view

    assert %{"incident" => %{"id" => _, "kind" => "crash", "source" => "cache/prices"}} = view
    assert %{"verdict" => %{"verdict" => "degraded"}} = view

    assert [%{"remedy" => "risky", "reversibility" => "reversible", "level" => nil}] =
             view["steps"]

    assert %{"gate" => %{"decision" => "approve"}, "proposer" => %{"origin" => "operator"}} = view
    assert [%{"event" => "approval_requested"}] = view["timeline"]
    refute Map.has_key?(view["incident"], "data")
  end

  test "an incident with a pending request isn't proposed for again", %{patient: p} do
    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(Application.fetch_env!(:healer, :healing), enabled: true, cooldown_ms: 0)
    )

    Application.put_env(:healer, :runbooks, [
      %{
        name: "test/risky-#{p}",
        patient: p,
        kind: "crash",
        source: "Elixir.Orders.Worker",
        steps: [%{remedy: "risky", params: %{}}]
      }
    ])

    session(p, [TestRemedies.Risky])
    degraded(p)

    eventually(fn ->
      match?([%{state: "awaiting_approval"}], Healing.treatments(p))
    end)

    for _ <- 1..3, do: degraded(p)
    _ = :sys.get_state(Healing)
    assert [%{state: "awaiting_approval"} = t] = Healing.treatments(p)
    assert %Request{state: "pending"} = Approvals.for_treatment(t.id)
  end

  test "past the bound, a proposal that needs people is denied, never left unseen",
       %{patient: p} do
    put_approvals(max_pending_per_patient: 0)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(Application.fetch_env!(:healer, :healing), enabled: true)
    )

    Application.put_env(:healer, :runbooks, [
      %{
        name: "test/full-#{p}",
        patient: p,
        kind: "crash",
        source: "Elixir.Orders.Worker",
        steps: [%{remedy: "risky", params: %{}}]
      }
    ])

    session(p, [TestRemedies.Risky])
    degraded(p)

    eventually(fn ->
      match?([%{state: "denied", reason: "approval_queue_full"}], Healing.treatments(p))
    end)
  end

  test "the kill switch is audited first", %{patient: _p} do
    assert {:error, :invalid_by} = Healing.kill_switch(true, [])
    assert :ok = Healing.kill_switch(true, by: "alice")
    assert Application.fetch_env!(:healer, :healing)[:kill_switch]
    assert :ok = Healing.kill_switch(false, by: "alice", channel: "api")
    refute Application.fetch_env!(:healer, :healing)[:kill_switch]

    assert [
             %{data: %{"on" => true, "by" => "alice"}},
             %{data: %{"on" => false, "channel" => "api"}}
           ] =
             Repo.all(from e in IntentEntry, where: e.event == "kill_switch", order_by: e.seq)
  end

  test "the sweep runs on its own when configured, and stops when it isn't" do
    put_approvals(sweep_ms: 60_000)
    send(Healing, :sweep)
    assert %{sweep: {tag, timer}} = :sys.get_state(Healing)
    assert is_integer(Process.read_timer(timer))

    # A sweep by hand replaces the pending timer: never two.
    send(Healing, :sweep)
    assert %{sweep: {tag2, _}} = :sys.get_state(Healing)
    assert tag2 != tag
    refute Process.read_timer(timer)

    # A stale timer message is ignored.
    send(Healing, {:sweep, tag})
    assert %{sweep: {^tag2, _}} = :sys.get_state(Healing)

    # Off: nothing left armed to sweep during a later test.
    put_approvals(sweep_ms: nil)
    send(Healing, :sweep)
    assert %{sweep: nil} = :sys.get_state(Healing)
  end

  test "an answer that can't be recorded is an error, not a crash", %{patient: p} do
    approver!("alice")
    degraded(p)
    {t, _r} = waiting(p, TestRemedies.Risky)
    pid = Process.whereis(Healing)

    # A decision with an approver that isn't a struct makes the rules raise.
    assert {:error, :not_recorded} =
             Healing.decide(%{
               request_id: Approvals.for_treatment(t.id).id,
               decision: :approve,
               approver: "nobody"
             })

    assert Process.whereis(Healing) == pid
  end
end
