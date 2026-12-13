defmodule Healer.Learning.LearningTest do
  @moduledoc """
  Learning without a probe: candidates and who may make them, promotion,
  learned runbooks' records, graduation and demotion, the Scribe's reports,
  similar incidents, the operator's commands.
  """
  use Healer.DataCase, async: false

  import Ecto.Query
  import Healer.LearningFixtures

  alias Healer.Healing
  alias Healer.Healing.{IntentEntry, IntentLog, Policy, Runbooks}
  alias Healer.Incidents.Incident
  alias Healer.Ingest.Throttle
  alias Healer.Learning

  alias Healer.Learning.{
    Candidate,
    Candidates,
    CLI,
    Library,
    Report,
    Runbook,
    Scribe,
    Similar,
    Track
  }

  @moduletag :capture_log

  setup do
    saved = for k <- [:learning, :runbooks], do: {k, Application.get_env(:healer, k)}
    on_exit(fn -> for {k, v} <- saved, do: Application.put_env(:healer, k, v) end)
    :ok
  end

  defp learning(kv),
    do:
      Application.put_env(
        :healer,
        :learning,
        Keyword.merge(Application.get_env(:healer, :learning), kv)
      )

  defp events, do: IntentEntry |> Repo.all() |> Enum.map(& &1.event)

  defp kept_candidate(p, attrs \\ %{}) do
    i = incident(p, attrs)
    signal_from(i, attrs[:sender] || "patient:" <> p)
    t = treatment(i, attrs)
    {Candidates.record(t), i, t}
  end

  defp learned(p, state, attrs \\ %{}) do
    Repo.insert!(%Runbook{
      name: "learned/#{p}/#{System.unique_integer([:positive])}",
      patient: p,
      kind: "crash",
      source: "cache/prices",
      subject: Map.get(attrs, :subject, "stale entries"),
      steps: [%{"remedy" => "bump", "params" => %{"by" => 1}}],
      executor: "patient",
      senders: ["patient"],
      origin: "learned",
      state: state,
      state_changed_at: attrs[:since] || DateTime.add(DateTime.utc_now(), -60, :second)
    })
  end

  defp runs(rb, i, states, attrs \\ %{}) do
    states
    |> Enum.with_index()
    |> Enum.map(fn {state, n} ->
      treatment(
        i,
        Map.merge(
          %{
            runbook: rb.name,
            origin: "runbook",
            state: state,
            inserted_at: DateTime.add(DateTime.utc_now(), n - 50, :second)
          },
          attrs
        )
      )
    end)
    |> List.last()
  end

  describe "candidates" do
    test "a kept, approved operator treatment becomes one, with its exact scope", %{patient: p} do
      {{:ok, c}, i, t} = kept_candidate(p)
      assert c.patient == p and c.source == "cache/prices" and c.subject == "stale entries"
      assert c.evidence == [i.id] and c.kept_count == 1
      assert c.executor == "patient" and c.senders == ["patient"]
      assert c.reversible and c.level == 2
      assert [%{event: "candidate_recorded"}] = IntentLog.for_treatment(t.id) |> tl()
    end

    test "another kept treatment of the same trigger adds evidence; the evidence is capped",
         %{patient: p} do
      {{:ok, c}, _, _} = kept_candidate(p)

      for _ <- 1..21 do
        {{:ok, _}, _, _} = kept_candidate(p)
      end

      c2 = Repo.get!(Candidate, c.id)
      assert c2.kept_count == 22
      assert length(c2.evidence) == 20
      assert Repo.aggregate(Candidate, :count) == 1
    end

    test "other steps or another scope are another candidate", %{patient: p} do
      {{:ok, a}, _, _} = kept_candidate(p)

      {{:ok, b}, _, _} =
        kept_candidate(p, %{executor: "probe:k8s", senders: ["probe:k8s"], sender: "probe:k8s"})

      assert a.id != b.id
    end

    test "never from a treatment that was rolled back, frozen, denied or never run", %{patient: p} do
      for state <- ~w(rolled_back rollback_failed interrupted denied awaiting_approval) do
        assert {{:skip, :not_kept}, _, _} = kept_candidate(p, %{state: state})
      end

      assert Repo.all(Candidate) == []
    end

    test "never from a runbook's own run, nor without a human's approval", %{patient: p} do
      assert {{:skip, :runbook}, _, _} =
               kept_candidate(p, %{origin: "runbook", runbook: "x", decision: "auto"})

      assert {{:skip, :not_approved}, _, _} = kept_candidate(p, %{approved: false})
    end

    test "never when a sender outside the treatment's senders reported the incident",
         %{patient: p} do
      i = incident(p)
      signal_from(i, "patient:" <> p)
      signal_from(i, "ingest:token-1")
      assert {:skip, :untrusted_sender} = Candidates.record(treatment(i))

      # Allowed when the treatment's senders name it (a human chose them).
      i2 = incident(p, %{source: "other"})
      signal_from(i2, "ingest:token-1")
      assert {:ok, c} = Candidates.record(treatment(i2, %{senders: ["ingest:token-1"]}))
      assert c.senders == ["ingest:token-1"]

      # A treatment from before senders were stored: its executor only.
      i3 = incident(p, %{source: "third"})
      signal_from(i3, "probe:k8s")
      assert {:skip, :untrusted_sender} = Candidates.record(treatment(i3, %{senders: nil}))
    end

    test "never from signals alone, an overflow incident, or steps that didn't all apply",
         %{patient: p} do
      i = incident(p)
      assert {:skip, :no_signals} = Candidates.record(treatment(i))

      o = incident("heals.overflow", %{source: "heals.overflow"})
      signal_from(o, "patient:heals.overflow")
      assert {:skip, :overflow} = Candidates.record(treatment(o))

      steps = [%{"remedy" => "bump", "params" => %{}, "outcome" => "applied_late"}]
      assert {{:skip, :not_applied}, _, _} = kept_candidate(p, %{steps: steps})

      orphan = %{treatment(i) | incident_id: nil}
      assert {:skip, :no_incident} = Candidates.record(orphan)
      gone = %{treatment(i) | incident_id: Ecto.UUID.generate()}
      assert {:skip, :no_incident} = Candidates.record(gone)
    end

    test "too many senders on one incident, or pending candidates for a patient: nothing more",
         %{patient: p} do
      i = incident(p)
      for n <- 1..101, do: signal_from(i, "probe:p#{n}")
      assert {:skip, :too_many_senders} = Candidates.record(treatment(i, %{senders: ["probe"]}))

      learning(max_pending_per_patient: 1)
      {{:ok, _}, _, _} = kept_candidate(p, %{source: "a"})
      assert {{:skip, :too_many_candidates}, _, _} = kept_candidate(p, %{source: "b"})
    end

    test "a trigger whose learned runbook already exists is covered", %{patient: p} do
      {{:ok, c}, _, _} = kept_candidate(p)
      {:ok, _} = Learning.promote(c.id, by: "bob")
      assert {{:skip, :covered}, _, _} = kept_candidate(p, %{source: "cache/prices"})
      # A promoted candidate takes no more evidence either: the runbook's record does.
      assert Repo.get!(Candidate, c.id).kept_count == 1
    end
  end

  describe "promotion" do
    test "only a human promotes; the runbook keeps the treatment's exact scope, in assist",
         %{patient: p} do
      {{:ok, c}, _, _} =
        kept_candidate(p, %{executor: "probe:k8s", senders: ["probe:k8s"], sender: "probe:k8s"})

      assert {:error, :invalid_by} = Learning.promote(c.id, [])
      assert {:error, :invalid_by} = Learning.promote(c.id, by: "")
      assert {:error, :invalid_by} = Learning.promote(c.id, by: "heals")
      assert {:error, :not_found} = Learning.promote(Ecto.UUID.generate(), by: "bob")
      assert {:error, :not_found} = Learning.promote("nope", by: "bob")

      {:ok, rb} = Learning.promote(c.id, by: String.duplicate("b", 100))
      assert byte_size(rb.promoted_by) == 64
      assert rb.state == "assist" and rb.origin == "learned"
      assert rb.executor == "probe:k8s" and rb.senders == ["probe:k8s"]
      assert rb.patient == p and rb.subject == "stale entries"
      assert rb.name == Candidates.name(c, c.steps_hash)
      assert {:error, {:not_pending, "promoted"}} = Learning.promote(c.id, by: "bob")

      [entry] = Repo.all(from e in IntentEntry, where: e.event == "runbook_promoted")
      assert entry.data["by"] == String.duplicate("b", 64)
      assert entry.data["senders"] == ["probe:k8s"]
      assert :ok = IntentLog.verify()

      [learned] = Library.active()
      assert learned.exact and learned.state == "assist"
      assert learned.executor == "probe:k8s" and learned.senders == ["probe:k8s"]
    end

    test "a runbook's name keeps only safe characters of a peer's strings" do
      name =
        Candidates.name(%{patient: "a\e[31m\nb/c", kind: "crash", source: "s", subject: nil}, "h")

      assert "learned/a__31m_b_c/crash/" <> hash = name
      assert hash =~ ~r/^[0-9a-f]{12}$/
    end

    test "a config runbook's name is never taken", %{patient: p} do
      {{:ok, c}, _, _} = kept_candidate(p)
      name = Candidates.name(c, c.steps_hash)

      Application.put_env(:healer, :runbooks, [
        %{name: name, patient: p, kind: "crash", steps: []}
      ])

      assert {:error, :name_taken} = Learning.promote(c.id, by: "bob")
    end

    test "a contract runbook naming a namespace is refused when stored, and one stored before stops the start",
         %{patient: p} do
      {{:ok, c}, _, _} = kept_candidate(p)
      steps = [%{"remedy" => "scale", "params" => %{"namespace" => "prod", "replicas" => 2}}]

      Repo.update_all(from(x in Candidate, where: x.id == ^c.id),
        set: [kind: "vital", source: "contract/latency", steps: steps]
      )

      assert {:error, :contract_namespace} = Learning.promote(c.id, by: "bob")
      assert %Candidate{state: "pending"} = Repo.get!(Candidate, c.id)

      bad = %Runbook{
        name: "bad-#{p}",
        patient: p,
        kind: "vital",
        source: "contract/latency",
        steps: steps,
        executor: "probe:#{p}",
        senders: ["probe:#{p}"],
        origin: "human",
        state: "assist",
        state_changed_at: DateTime.utc_now()
      }

      # The database refuses one that can match, inserted or updated to it.
      assert_raise Ecto.ConstraintError, ~r/runbooks_contract_without_namespace/, fn ->
        Repo.insert!(bad)
      end

      retired = Repo.insert!(%{bad | state: "retired"})

      assert_raise Postgrex.Error, ~r/runbooks_contract_without_namespace/, fn ->
        Repo.update_all(from(r in Runbook, where: r.id == ^retired.id), set: [state: "auto"])
      end

      assert :ignore = Candidates.check_stored()

      # One stored before the constraint stops the healer at start, until
      # it is retired.
      Repo.query!("ALTER TABLE runbooks DROP CONSTRAINT runbooks_contract_without_namespace")
      Repo.update_all(from(r in Runbook, where: r.id == ^retired.id), set: [state: "auto"])
      assert {:error, {:stored_runbook, why}} = Candidates.check_stored()
      assert why =~ "bad-#{p}" and why =~ "mix healer.learning retire"
      {:ok, _} = Learning.retire("bad-#{p}", by: "bob")
      assert :ignore = Candidates.check_stored()
    end

    test "rejected candidates stay rejected", %{patient: p} do
      {{:ok, c}, _, _} = kept_candidate(p)
      assert {:error, :invalid_by} = Learning.reject(c.id, [])
      {:ok, r} = Learning.reject(c.id, by: "bob", reason: "too broad")
      assert r.state == "rejected" and r.decided_by == "bob"
      assert {:error, {:not_pending, "rejected"}} = Learning.promote(c.id, by: "bob")
      assert "candidate_rejected" in events()
      assert Learning.candidates() == []
      assert [_] = Learning.candidates("rejected")

      # More kept treatments add evidence, but it stays rejected.
      {{:ok, again}, _, _} = kept_candidate(p)
      assert again.id == c.id and again.state == "rejected"
    end

    test "a runbook retired while an incident is evaluated starts nothing", %{patient: p} do
      healing = Application.fetch_env!(:healer, :healing)
      on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
      Application.put_env(:healer, :healing, Keyword.put(healing, :cooldown_ms, 0))

      rb = learned(p, "auto")
      Library.invalidate()
      i = incident(p, %{status: "open"})
      signal_from(i, "patient:" <> p)
      assert {:propose, _, %{state: "auto"} = plan} = Healing.evaluate(i)

      {:ok, _} = Learning.retire(rb.name, by: "bob")
      assert Healing.commit(i, plan) == nil
      assert Healing.treatments(p) == []
    end

    test "the last check before a run reads the runbook's state from the database",
         %{patient: p} do
      learning(cache_ms: 60_000)
      healing = Application.fetch_env!(:healer, :healing)
      on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
      Application.put_env(:healer, :healing, Keyword.put(healing, :cooldown_ms, 0))

      rb = learned(p, "auto")
      Library.invalidate()
      i = incident(p, %{status: "open"})
      signal_from(i, "patient:" <> p)
      assert {:propose, _, %{state: "auto"} = plan} = Healing.evaluate(i)

      # Retired behind the cache's back: the cache still says auto.
      Repo.update_all(from(r in Runbook, where: r.id == ^rb.id), set: [state: "retired"])
      assert [%{state: "auto"}] = Library.active()
      assert Healing.commit(i, plan) == nil
      assert Healing.treatments(p) == []
    end

    test "a retired runbook never matches", %{patient: p} do
      {{:ok, c}, i, _} = kept_candidate(p)
      {:ok, rb} = Learning.promote(c.id, by: "bob")
      assert {:ok, %{name: name}} = Runbooks.match(i, ["patient:" <> p])
      assert name == rb.name

      assert {:error, :invalid_by} = Learning.retire(rb.name, by: nil)
      assert {:error, :not_found} = Learning.retire("learned/none", by: "bob")
      {:ok, _} = Learning.retire(rb.name, by: "bob")
      assert {:error, :retired} = Learning.retire(rb.name, by: "bob")
      assert Runbooks.match(i, ["patient:" <> p]) == :none
      assert "runbook_retired" in events()
    end
  end

  describe "learned runbooks" do
    test "a database that can't be read gives no database runbooks", %{patient: p} do
      learned(p, "assist")
      Library.invalidate()
      # The last statement of the test: the error ends the test's transaction.
      Repo.query!("ALTER TABLE runbooks RENAME TO runbooks_gone")
      assert Library.active() == []
      # Nor a state for the last check before a run: it is gone.
      assert Library.state("learned/any") == nil
    end

    test "match exactly: patient, kind, source and subject; params as stored", %{patient: p} do
      learned(p, "assist", %{subject: nil})
      Library.invalidate()
      i = incident(p, %{subject: nil, status: "open"})
      # Only an incident with a signal of one of its senders.
      assert Runbooks.match(i, ["patient:" <> p]) == :none
      signal_from(i, "patient:" <> p)
      assert {:ok, plan} = Runbooks.match(i, ["patient:" <> p])
      assert plan.state == "assist" and plan.origin == "runbook"
      assert plan.steps == [%{remedy: "bump", params: %{"by" => 1}}]

      other = incident(p, %{subject: "another", status: "open"})
      assert Runbooks.match(other, ["patient:" <> p]) == :none
      # Only the senders it names trigger it.
      assert Runbooks.match(i, ["ingest:token-1"]) == :none
    end

    test "config runbooks come first and win a name", %{patient: p} do
      rb = learned(p, "assist")
      config = %{name: rb.name, patient: p, kind: "crash", steps: []}
      Application.put_env(:healer, :runbooks, [config])
      Library.invalidate()
      assert [%{name: "heals/smoke"}, ^config] = Runbooks.all()
    end

    test "the cache is reloaded after cache_ms, and cleared by changes", %{patient: p} do
      learning(cache_ms: 60_000)
      assert Library.active() == []
      learned(p, "assist")
      # Written behind the cache's back (another process): not seen yet.
      assert Library.active() == []
      Library.invalidate()
      assert [_] = Library.active()
      learning(cache_ms: 0)
      learned(p, "auto")
      assert length(Library.active()) == 2
    end

    test "a load that overlaps a change never stores the old list", %{patient: p} do
      learning(cache_ms: 60_000)
      rb = learned(p, "auto")
      Library.invalidate()
      me = self()
      id = {__MODULE__, :overlap, p}

      # Right after the load reads the runbooks (still auto), and before it
      # stores them, the runbook is retired and the cache cleared.
      :telemetry.attach(
        id,
        [:healer, :repo, :query],
        fn _event, _measure, meta, _ ->
          if self() == me and meta.source == "runbooks" and Process.delete(id) do
            Repo.update_all(from(r in Runbook, where: r.id == ^rb.id), set: [state: "retired"])
            Library.invalidate()
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      Process.put(id, true)
      assert [%{state: "auto"}] = Library.active()
      assert Library.active() == []
    end

    test "demotion: rolled back twice in its last five runs drops it to assist", %{patient: p} do
      rb = learned(p, "auto")
      i = incident(p)
      t = runs(rb, i, ~w(kept kept rolled_back kept))
      assert Track.after_run(t) == :unchanged
      t = runs(rb, i, ~w(rollback_failed))
      assert Track.after_run(t) == :demoted
      assert Repo.get!(Runbook, rb.id).state == "assist"
      [e] = Repo.all(from e in IntentEntry, where: e.event == "runbook_demoted")
      assert e.data["by"] == "heals" and e.data["not_kept"] == 2
    end

    test "a state change read before a concurrent retire never brings the runbook back",
         %{patient: p} do
      rb = learned(p, "auto")
      # Read as auto (the learning server's after_run), then retired beside it
      # (mix healer.learning retire), then the stale demotion is written.
      {:ok, _} = Learning.retire(rb.name, by: "bob")
      assert {:error, {:changed, "retired"}} = Candidates.set_state(rb, "assist")
      assert Repo.get!(Runbook, rb.id).state == "retired"
      assert "runbook_state_conflict" in events()

      # The same for a candidate decided between the read and the write.
      {{:ok, c}, _, _} = kept_candidate(p, %{source: "race"})

      Repo.update_all(from(x in Healer.Learning.Candidate, where: x.id == ^c.id),
        set: [state: "rejected"]
      )

      assert {:error, {:not_pending, "rejected"}} = Learning.promote(c.id, by: "bob")
      assert {:error, {:not_pending, "rejected"}} = Learning.reject(c.id, by: "bob")
      refute Repo.exists?(from r in Runbook, where: r.candidate_id == ^c.id)
    end

    test "graduation is off by default", %{patient: p} do
      rb = learned(p, "assist")
      t = runs(rb, incident(p), List.duplicate("kept", 6))
      assert Track.after_run(t) == :unchanged
    end

    test "graduation after n kept runs in a row, reversible and level 2 at most", %{patient: p} do
      learning(auto_after: 3)
      rb = learned(p, "assist")
      i = incident(p)
      assert Track.after_run(runs(rb, i, ~w(kept rolled_back kept))) == :unchanged
      assert Track.after_run(runs(rb, i, ~w(kept kept kept))) == :graduated
      assert Repo.get!(Runbook, rb.id).state == "auto"
      assert "runbook_graduated" in events()
    end

    test "never graduates at level 3, with a forward-only step, or on runs before its last change",
         %{patient: p} do
      learning(auto_after: 2)
      i = incident(p)

      rb = learned(p, "assist")
      assert Track.after_run(runs(rb, i, ~w(kept kept), %{level: 3})) == :unchanged

      rb = learned(p, "assist")

      assert Track.after_run(runs(rb, i, ~w(kept kept), %{reversibility: "forward_only"})) ==
               :unchanged

      rb = learned(p, "assist", %{since: DateTime.utc_now()})
      assert Track.after_run(runs(rb, i, ~w(kept kept))) == :unchanged
    end

    test "a config runbook's runs are tracked; it is never demoted or graduated", %{patient: p} do
      Application.put_env(:healer, :runbooks, [
        %{name: "cfg/one", patient: p, kind: "crash", steps: []}
      ])

      i = incident(p)
      t = runs(%{name: "cfg/one"}, i, ~w(kept rolled_back interrupted))
      assert Track.after_run(t) == :unchanged

      assert [%{name: "cfg/one", origin: "human", where: "config"} = r] = Learning.runbooks()
      assert %{runs: 3, kept: 1, rolled_back: 1, failed: 1, success_rate: 0.33} = r
      assert r.last == ["frozen", "rolled_back", "kept"]
    end
  end

  describe "the policy gate" do
    test "tighten only ever turns auto into approve" do
      assert Policy.tighten({:auto, :level_2}, %{origin: "operator"}) ==
               {:approve, :operator_proposed}

      assert Policy.tighten({:auto, :low_level}, %{origin: "runbook", state: "assist"}) ==
               {:approve, :learned_assist}

      for {level, rev} <- [{3, true}, {1, false}] do
        assert Policy.tighten({:auto, :x}, %{
                 origin: "runbook",
                 state: "auto",
                 level: level,
                 reversible?: rev
               }) == {:approve, :learned_needs_approval}
      end

      ok = %{origin: "runbook", state: "auto", level: 2, reversible?: true}
      assert Policy.tighten({:auto, :level_2}, ok) == {:auto, :level_2}

      assert Policy.tighten({:auto, :level_2}, %{origin: "runbook", state: nil}) ==
               {:auto, :level_2}

      for d <- [{:deny, :frozen}, {:suggest, :observe_mode}, {:approve, :needs_approval}],
          proposal <- [%{origin: "operator"}, %{state: "assist"}, ok] do
        assert Policy.tighten(d, proposal) == d
      end
    end
  end

  describe "operator proposals" do
    test "are checked before anything is recorded", %{patient: p} do
      open = incident(p, %{status: "open"})
      step = [%{remedy: "bump", params: %{}}]

      assert {:error, :invalid_by} = Healing.propose(open.id, step, [])
      assert {:error, :invalid_steps} = Healing.propose(open.id, [], by: "a")

      assert {:error, :invalid_steps} =
               Healing.propose(open.id, List.duplicate(hd(step), 9), by: "a")

      assert {:error, :invalid_steps} = Healing.propose(open.id, [%{remedy: ""}], by: "a")
      assert {:error, :invalid_steps} = Healing.propose(open.id, [%{name: "x"}], by: "a")

      assert {:error, :invalid_steps} =
               Healing.propose(open.id, [%{remedy: "x", params: 1}], by: "a")

      big = %{"x" => String.duplicate("y", 5_000)}

      assert {:error, :invalid_steps} =
               Healing.propose(open.id, [%{remedy: "x", params: big}], by: "a")

      assert {:error, :invalid_steps} = Healing.propose(open.id, :nope, by: "a")

      assert {:error, :invalid_executor} =
               Healing.propose(open.id, step, by: "a", executor: :root)

      assert {:error, :invalid_executor} = Healing.propose(open.id, step, by: "a", senders: [])
      assert {:error, :invalid_executor} = Healing.propose(open.id, step, by: "a", senders: ["x"])
      assert {:error, :not_found} = Healing.propose(Ecto.UUID.generate(), step, by: "a")
      assert {:error, :not_found} = Healing.propose("nope", step, by: "a")

      closed = incident(p)
      assert {:error, :incident_closed} = Healing.propose(closed.id, step, by: "a")

      # Anything that raises is the caller's error; the healer carries on.
      assert {:error, :not_recorded} = Healing.propose(open.id, step, %{by: "a"})
      assert Process.alive?(Process.whereis(Healing))

      treatment(open, %{state: "applying", approved: false})
      assert {:error, :busy} = Healing.propose(open.id, step, by: "a")
    end

    test "without a probe the gate denies it; it is recorded with who proposed it",
         %{patient: p} do
      open = incident(p, %{status: "open"})

      {:ok, t} =
        Healing.propose(open.id, [%{remedy: :bump, params: %{by: 1}}],
          by: "alice",
          executor: "probe:k8s",
          senders: ["probe:k8s", :ingest]
        )

      assert t.state == "denied" and t.reason =~ "verdict_unknown"
      assert t.executor == "probe:k8s" and t.senders == ["probe:k8s", "ingest"]
      assert [%{"remedy" => "bump", "params" => %{"by" => 1}}] = t.steps
      [proposed] = IntentLog.for_treatment(t.id)
      assert proposed.data["by"] == "alice" and proposed.data["origin"] == "operator"
      assert {:error, :invalid_by} = Healing.approve(t.id, by: "")
    end
  end

  describe "the Scribe" do
    test "writes a closed incident's report once, and it can't be changed", %{patient: p} do
      i = incident(p)
      signal_from(i, "patient:" <> p, 3)
      signal_from(i, "ingest:token-1")
      t = treatment(i)
      {:ok, _} = IntentLog.append(t.id, "kept", %{verdict: "healthy"})

      {:ok, r} = Scribe.write(i.id)
      assert r.outcome == "kept"
      assert r.report["signals"]["total"] == 4
      assert [%{"sender" => "patient:" <> _, "count" => 3}, _] = r.report["signals"]["by_sender"]
      [tr] = r.report["treatments"]
      assert tr["verdict"] == "healthy"
      assert [%{"by" => "alice", "seq" => seq}] = tr["approvals"]
      assert Enum.any?(tr["intent"], &(&1["seq"] == seq and byte_size(&1["hash"]) == 96))
      assert {:ok, ^r} = Scribe.write(i.id)

      assert_raise Postgrex.Error, ~r/immutable/, fn ->
        r |> Ecto.Changeset.change(outcome: "rolled_back") |> Repo.update!()
      end
    end

    test "approvals and the verdict are read past the first entries; a cut log is noted",
         %{patient: p} do
      i = incident(p)
      t = treatment(i, %{approved: false})

      for _ <- 1..60,
          do: {:ok, _} = IntentLog.append(t.id, "approval_refused", %{reason: "busy", by: "bob"})

      {:ok, _} = IntentLog.append(t.id, "approved", %{by: "bob"})
      {:ok, _} = IntentLog.append(t.id, "kept", %{verdict: "healthy"})

      {:ok, r} = Scribe.write(i.id)
      [tr] = r.report["treatments"]
      assert [%{"by" => "bob"}] = tr["approvals"]
      assert tr["verdict"] == "healthy"
      assert tr["intent_truncated"]
      md = Scribe.render(r)
      assert md =~ "- Verification: healthy"
      assert md =~ "of #{tr["intent_total"]} entries"
    end

    test "an applied step's detail from the probe is in the report", %{patient: p} do
      i = incident(p)

      treatment(i, %{
        steps: [
          %{
            "remedy" => "isolate_workload",
            "params" => %{},
            "outcome" => "applied",
            "detail" => "connections established before the policy may survive"
          }
        ]
      })

      {:ok, r} = Scribe.write(i.id)
      assert [%{"detail" => "connections established" <> _}] = hd(r.report["treatments"])["steps"]

      assert Scribe.render(r) =~
               "`applied` `connections established before the policy may survive`"
    end

    test "a report can't be removed", %{patient: p} do
      {:ok, r} = Scribe.write(incident(p).id)
      assert_raise Postgrex.Error, ~r/immutable/, fn -> Repo.delete!(r) end
    end

    test "nor its summary changed once set", %{patient: p} do
      i = incident(p)
      {:ok, _} = Scribe.write(i.id)
      {:ok, r} = Learning.summarize(i.id, "first")

      assert_raise Postgrex.Error, ~r/immutable/, fn ->
        r |> Ecto.Changeset.change(summary: "second") |> Repo.update!()
      end
    end

    test "the summary is set once (an agent's, later)", %{patient: p} do
      i = incident(p)
      {:ok, _} = Scribe.write(i.id)
      {:ok, r} = Learning.summarize(i.id, "A stale cache; reset fixed it.")
      assert r.summary =~ "stale cache"
      assert {:error, :already_summarized} = Learning.summarize(i.id, "again")
      assert {:error, :not_found} = Learning.summarize(Ecto.UUID.generate(), "x")
      assert {:error, :not_found} = Learning.summarize("nope", "x")
      {:ok, md} = Learning.report(i.id)
      assert md =~ "A stale cache; reset fixed it."
    end

    test "waits for an open incident and a treatment in flight", %{patient: p} do
      open = incident(p, %{status: "open"})
      assert {:error, :incident_open} = Learning.report(open.id)
      assert {:error, :not_found} = Learning.report(Ecto.UUID.generate())
      assert {:error, :not_found} = Learning.report("nope")

      i = incident(p)
      treatment(i, %{state: "verifying"})
      assert {:error, :in_flight} = Scribe.write(i.id)
    end

    test "reports of untreated incidents have a budget; treated ones don't", %{patient: p} do
      learning(untreated_reports_per_hour: 2)
      Throttle.reset()
      on_exit(&Throttle.reset/0)

      for i <- 1..2, do: assert({:ok, _} = Scribe.write(incident(p, %{source: "u#{i}"}).id))
      over = incident(p, %{source: "u3"})
      assert {:error, :untreated_over_budget} = Scribe.write(over.id)
      refute Repo.get_by(Report, incident_id: over.id)

      treated = incident(p, %{source: "t"})
      treatment(treated, %{state: "kept"})
      assert {:ok, %{outcome: "kept"}} = Scribe.write(treated.id)
    end

    test "the untreated budget is each patient's own; an operator's report is outside it",
         %{patient: p} do
      learning(untreated_reports_per_hour: 2, untreated_reports_per_hour_total: 3)
      Throttle.reset()
      on_exit(&Throttle.reset/0)

      for i <- 1..3, do: Scribe.write(incident(p, %{source: "u#{i}"}).id)
      # Another patient still has its own share.
      assert {:ok, _} = Scribe.write(incident(p <> "-b", %{source: "u"}).id)
      # Past the total, no patient has one.
      assert {:error, :untreated_over_budget} =
               Scribe.write(incident(p <> "-c", %{source: "u"}).id)

      # An operator asks for the report: it is written.
      over = incident(p, %{source: "u9"})
      assert {:ok, md} = Learning.report(over.id)
      assert is_binary(md)
    end

    test "one sender's untreated incidents use up its own share first, not the others'",
         %{patient: p} do
      learning(
        untreated_reports_per_hour_per_sender: 2,
        untreated_reports_per_hour: 3,
        untreated_reports_per_hour_total: 4
      )

      Throttle.reset()
      on_exit(&Throttle.reset/0)

      flood = fn patient, source ->
        i = incident(patient, %{source: source})
        signal_from(i, "ingest:flood")
        Scribe.write(i.id)
      end

      # Its share used up, over any patients it may report for.
      assert {:ok, _} = flood.(p, "f1")
      assert {:ok, _} = flood.(p <> "-b", "f2")
      assert {:error, :untreated_over_budget} = flood.(p <> "-c", "f3")
      assert {:error, :untreated_over_budget} = flood.(p, "f4")

      # The patient's own app still gets its reports, also of an incident
      # the flooding sender reported first.
      mine = incident(p, %{source: "m1"})
      signal_from(mine, "patient:" <> p)
      assert {:ok, _} = Scribe.write(mine.id)

      both = incident(p, %{source: "m2"})
      signal_from(both, "ingest:flood")
      signal_from(both, "patient:" <> p)
      assert {:ok, _} = Scribe.write(both.id)
    end

    test "outcomes: untreated, frozen first, the latest that ran, denied", %{patient: p} do
      i = incident(p)
      assert {:ok, %{outcome: "untreated"}} = Scribe.write(i.id)

      i = incident(p, %{source: "a"})
      treatment(i, %{state: "kept"})
      treatment(i, %{state: "interrupted"})
      assert {:ok, %{outcome: "frozen"}} = Scribe.write(i.id)

      i = incident(p, %{source: "b"})
      treatment(i, %{state: "rolled_back"})
      treatment(i, %{state: "kept"})
      treatment(i, %{state: "denied", approved: false})
      assert {:ok, %{outcome: "kept"}} = Scribe.write(i.id)

      i = incident(p, %{source: "c"})
      treatment(i, %{state: "denied", approved: false})
      assert {:ok, %{outcome: "denied"}} = Scribe.write(i.id)
    end

    test "waits while a treatment waits for people; its end, run or not, writes it",
         %{patient: p} do
      learning(enabled: true)

      for {waiting, ending} <- [{"awaiting_approval", "denied"}, {"suggested", "expired"}] do
        i = incident(p, %{source: "w-#{waiting}"})
        t = treatment(i, %{state: waiting, approved: false})
        assert {:error, :in_flight} = Scribe.write(i.id)

        Healing.set_state!(t, ending, "test")
        Learning.Server.sync()
        assert %{outcome: outcome} = Repo.get_by!(Learning.Report, incident_id: i.id)
        assert outcome == Learning.Similar.outcome(ending)
      end
    end

    test "says how many treatments there were, keeps those that ran, and its outcome is over all",
         %{patient: p} do
      i = incident(p)
      now = DateTime.utc_now()
      at = fn n -> DateTime.add(now, n - 100, :second) end
      ran = treatment(i, %{state: "kept", inserted_at: at.(0), approved: false})

      for n <- 1..25,
          do: treatment(i, %{state: "denied", inserted_at: at.(n), approved: false})

      # The newest ran last and was rolled back.
      treatment(i, %{state: "rolled_back", inserted_at: at.(30), approved: false})

      {:ok, r} = Scribe.write(i.id)
      assert r.report["treatments_total"] == 27
      assert r.report["treatments_truncated"] == true
      ids = Enum.map(r.report["treatments"], & &1["id"])
      assert length(ids) == 20 and ran.id in ids
      assert r.outcome == "rolled_back"
      assert Enum.all?(r.report["treatments"], &(&1["intent_truncated"] == false))
    end

    test "format characters (bidi, zero-width) never reach the Markdown as they are" do
      for c <- ["\u202E", "\u200B", "\u2066", "\uFEFF"] do
        refute Scribe.code("abc" <> c <> "def") =~ c
      end

      assert Scribe.code("a\u202Eb") == "`a?b`"
    end

    test "a peer's strings stay one code span in Markdown", %{patient: p} do
      i = incident(p, %{source: "evil`\n# Heading\r\n[x](http://e)|", subject: nil})
      signal_from(i, "ingest:`tok`\n- fake")
      steps = [%{"remedy" => "bump", "params" => %{"k" => "v`\n", "n" => %{"deep" => [1, "x"]}}}]
      treatment(i, %{steps: steps})

      {:ok, md} = Learning.report(i.id)
      refute md =~ "\n# Heading"
      refute md =~ "\n- fake"
      assert md =~ "`evil' # Heading  [x](http://e)¦`"
      assert md =~ "subject: `-`"
    end

    test "a backslash before a pipe can't end a step's table cell or code span", %{patient: p} do
      i = incident(p)
      bad = "[open runbook](https://evil.example)\\|![x](https://evil.example/i.png)\\`"

      treatment(i, %{
        steps: [%{"remedy" => "bump", "params" => %{}, "outcome" => bad, "detail" => bad}]
      })

      {:ok, md} = Learning.report(i.id)
      [row] = md |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "| 0 |"))
      refute row =~ "\\"
      # Six cell delimiters: five cells, each code span closed in its own cell.
      assert row |> String.graphemes() |> Enum.count(&(&1 == "|")) == 6
      assert Scribe.code("a\\|b\\`c") == "`a⧵¦b⧵'c`"
    end
  end

  describe "similar incidents" do
    test "fingerprint, then kind and source, then text; with outcomes", %{patient: p} do
      now = DateTime.utc_now()
      base = incident(p, %{status: "open"})
      same = incident(p, %{first_seen_at: DateTime.add(now, -60, :second)})
      treatment(same, %{state: "rolled_back"})

      sibling =
        incident(p, %{subject: "cold entries", first_seen_at: DateTime.add(now, -30, :second)})

      words = incident("other-#{p}", %{source: "prices cache", subject: "entries stale"})
      _unrelated = incident("other-#{p}", %{kind: "oom", source: "db", subject: "pool"})

      [a, b, c] = Learning.similar(base, 5)

      assert {a.incident_id, a.match, a.score, a.outcome} ==
               {same.id, :fingerprint, 1.0, "rolled_back"}

      assert {b.incident_id, b.match, b.score, b.outcome} ==
               {sibling.id, :trigger, 0.8, "untreated"}

      assert {c.incident_id, c.match} == {words.id, :text}
      assert c.score > 0.3 and c.score < 0.8

      assert Learning.advice(base) =~ "same fingerprint) was rolled back last time"
      assert [%{incident_id: _}] = Learning.similar(base, 1)
      assert length(Learning.similar(base.id, 5)) == 3

      assert [%{"match" => "text", "outcome" => _} | _] =
               Learning.similar_incidents("stale entries in the prices cache")
    end

    test "is bounded: limit, window, scan, text size", %{patient: p} do
      old = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
      base = incident(p, %{status: "open"})
      _too_old = incident(p, %{first_seen_at: old})
      for _ <- 1..25, do: incident(p)

      assert length(Learning.similar(base, 1_000)) == 20
      assert length(Learning.similar(base, 0)) == 5
      learning(similar: [scan: 3])
      assert length(Learning.similar("crash cache prices stale entries", 50)) == 3

      huge = String.duplicate("stale entries cache ", 100_000)
      {us, _} = :timer.tc(fn -> Learning.similar(huge, 5) end)
      assert us < 2_000_000
      assert Learning.similar("", 5) == []
      assert Learning.advice(incident("lonely-#{p}", %{status: "open"})) == nil
    end

    test "advice names how the last similar incident ended", %{patient: p} do
      for {state, phrase} <- [
            {"kept", "healed and kept"},
            {"interrupted", "frozen (rollback failed or interrupted)"},
            {"denied", "denied by the policy gate"},
            {"suggested", "proposed but never run"},
            {"verifying", "in_progress"}
          ] do
        source = "advice-" <> state
        past = incident(p, %{source: source})
        treatment(past, %{state: state, approved: false})
        now = incident(p, %{source: source, subject: "other", status: "open"})
        assert Learning.advice(now) =~ "same trigger) was #{phrase} last time"
      end
    end

    test "newer untreated incidents don't hide the last treated one from the advice", %{
      patient: p
    } do
      now = DateTime.utc_now()
      treated = incident(p, %{first_seen_at: DateTime.add(now, -600, :second)})
      treatment(treated, %{state: "rolled_back"})

      # Another sender's signals of the same problem, left untreated, newer.
      for s <- 1..5, do: incident(p, %{first_seen_at: DateTime.add(now, -s, :second)})

      base = incident(p, %{status: "open"})
      assert Learning.advice(base) =~ "(#{String.slice(treated.id, 0, 8)}, same fingerprint)"
      assert Learning.advice(base) =~ "was rolled back last time"
    end

    test "outcome names" do
      assert Enum.map(
               ~w(kept rolled_back rollback_failed interrupted denied suggested applying),
               &Similar.outcome/1
             ) ==
               ~w(kept rolled_back frozen frozen denied not_run in_progress)
    end
  end

  describe "the server" do
    test "writes reports of incidents closed while it was away, and survives a bad event",
         %{patient: p} do
      learning(enabled: true)
      i = incident(p)
      send(Learning.Server, :sweep)
      Learning.Server.sync()
      assert %Report{outcome: "untreated"} = Repo.get_by(Report, incident_id: i.id)

      GenServer.cast(Learning.Server, {:closed, "not-a-uuid"})
      Learning.Server.sync()
      assert Process.alive?(Process.whereis(Learning.Server))
    end

    test "the start-up sweep writes every treated incident's report first, past any flood",
         %{patient: p} do
      learning(enabled: true, untreated_reports_per_hour: 2)
      Throttle.reset()
      on_exit(&Throttle.reset/0)

      earlier = DateTime.add(DateTime.utc_now(), -3_600, :second)

      treated =
        for k <- 1..105 do
          i = incident(p, %{source: "t#{k}"})
          treatment(i, %{state: "kept"})
          Repo.update!(Ecto.Changeset.change(i, closed_at: earlier))
        end

      for k <- 1..120, do: incident(p, %{source: "u#{k}"})
      send(Learning.Server, :sweep)
      Learning.Server.sync()

      for i <- treated, do: assert(%Report{} = Repo.get_by(Report, incident_id: i.id))
    end

    test "does nothing while disabled", %{patient: p} do
      learning(enabled: false)
      i = incident(p)
      :telemetry.execute([:healer, :incident, :closed], %{}, %{incident: i})
      Learning.Server.sync()
      assert Repo.get_by(Report, incident_id: i.id) == nil
    end
  end

  describe "the operator's commands" do
    test "candidates, promote, reject, retire, runbooks, report, similar", %{patient: p} do
      assert {:ok, "No candidates."} = CLI.run(["candidates"])
      {{:ok, c}, i, _} = kept_candidate(p)
      {{:ok, c2}, _, _} = kept_candidate(p, %{source: "other"})

      {:ok, list} = CLI.run(["candidates"])
      assert list =~ c.id and list =~ "kept 1x"

      assert {:error, "Not promoted: :invalid_by."} = CLI.run(["promote", c.id])
      {:ok, out} = CLI.run(["promote", c.id, "--by", "bob"])
      assert out =~ "Promoted: learned/" and out =~ "(assist), by bob."
      {:ok, out} = CLI.run(["candidates", "promoted"])
      assert out =~ "decided by `bob`"

      assert {:error, _} = CLI.run(["reject", c.id, "--by", "bob"])

      assert {:ok, "Rejected: " <> _} =
               CLI.run(["reject", c2.id, "--by", "bob", "--reason", "no"])

      {:ok, rbs} = CLI.run(["runbooks"])
      assert rbs =~ "[learned, database, assist]  runs 0" and rbs =~ "success -; last: -"

      [rb] = Repo.all(Runbook)
      treatment(i, %{runbook: rb.name, origin: "runbook"})
      {:ok, rbs} = CLI.run(["runbooks"])
      assert rbs =~ "runs 1: kept 1, rolled back 0, failed 0, success 100%; last: kept"

      assert {:ok, "Retired: " <> _} = CLI.run(["retire", rb.name, "--by", "bob"])
      assert {:error, "Not retired: :retired."} = CLI.run(["retire", rb.name, "--by", "bob"])

      {:ok, md} = CLI.run(["report", i.id])
      assert md =~ "# Incident report"
      assert {:error, "No report: :not_found."} = CLI.run(["report", "nope"])

      {:ok, sim} = CLI.run(["similar", "stale", "entries", "--limit", "2"])
      assert sim =~ "text"
      assert {:ok, "No similar incidents."} = CLI.run(["similar", "zzz"])
      assert {:error, "usage:" <> _} = CLI.run(["what"])
      assert {:error, "usage:" <> _} = CLI.run([])
    end

    test "mix healer.learning prints, and fails on an error" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      Mix.Tasks.Healer.Learning.run(["candidates"])
      assert_received {:mix_shell, :info, ["No candidates."]}
      assert_raise Mix.Error, ~r/usage/, fn -> Mix.Tasks.Healer.Learning.run(["nope"]) end
    end
  end

  test "an incident that isn't in the database has no similar ones by id" do
    assert Learning.similar(Ecto.UUID.generate(), 5) == []
    assert %Incident{} = struct(Incident)
  end
end
