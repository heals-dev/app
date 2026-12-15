defmodule Healer.Healing.SecurityTest do
  @moduledoc """
  The security class by rule, evidence before action, and the freeze
  (docs/23-security-response.md).
  """
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Approvals
  alias Healer.Healing
  alias Healer.Healing.{Evidence, Executor, IntentLog, Policy, Security, Treatment}
  alias Healer.Learning.Scribe
  alias Healer.ProbeLink.Session
  alias HealProtocol.JSON
  alias Heals.V1

  @moduletag :capture_log

  setup do
    healing = Application.fetch_env!(:healer, :healing)
    ingest = Application.fetch_env!(:healer, :http_ingest)
    runbooks = Application.get_env(:healer, :runbooks)

    on_exit(fn ->
      Application.put_env(:healer, :healing, healing)
      Application.put_env(:healer, :http_ingest, ingest)
      Application.put_env(:healer, :runbooks, runbooks)
    end)

    :ok
  end

  defp rules(list), do: put_healing(security_signals: list)

  defp put_healing(kw),
    do:
      Application.put_env(
        :healer,
        :healing,
        Keyword.merge(Application.fetch_env!(:healer, :healing), kw)
      )

  defp incident(p, sender, overrides \\ %{}) do
    {:ok, id} =
      Healer.Triage.ingest(
        signal(
          p,
          Map.merge(%{kind: :log, subject: "s#{System.unique_integer([:positive])}"}, overrides)
        ),
        sender
      )

    Repo.get!(Healer.Incidents.Incident, id)
  end

  describe "the class, by rule" do
    test "a sender's signals, or only its listed sources and kinds; never another sender's",
         %{patient: p} do
      rules([
        %{sender: "ingest:falco"},
        %{sender: "ingest:am", sources: ["KyvernoPrivileged"]},
        %{sender: "ingest:hubble", kinds: ["vital"]}
      ])

      assert Security.incident?(incident(p, "ingest:falco", %{source: "anything"}))
      assert Security.incident?(incident(p, "ingest:am", %{source: "KyvernoPrivileged"}))
      refute Security.incident?(incident(p, "ingest:am", %{source: "HighLatency"}))
      refute Security.incident?(incident(p, "ingest:hubble", %{source: "flows"}))

      assert Security.incident?(
               incident(p, "ingest:hubble", %{kind: :vital, source: "flows", data: %{value: 1}})
             )

      # The patient's own app naming a detector's source: not security.
      refute Security.incident?(incident(p, "patient:" <> p, %{source: "KyvernoPrivileged"}))
    end

    test "no rules, no security; an ingest token marked security is a rule for its sender",
         %{patient: p} do
      rules([])
      refute Security.incident?(incident(p, "ingest:falco"))

      Application.put_env(
        :healer,
        :http_ingest,
        Keyword.put(Application.fetch_env!(:healer, :http_ingest), :tokens, [
          %{token: String.duplicate("f", 32), patients: [p], id: "falco", security: true},
          %{token: String.duplicate("o", 32), patients: [p], id: "otel"}
        ])
      )

      assert Security.rules() == [%{sender: "ingest:falco", sources: nil, kinds: nil}]
      assert Security.incident?(incident(p, "ingest:falco", %{source: "shell"}))
      refute Security.incident?(incident(p, "ingest:otel", %{source: "shell"}))
    end

    test "check/0 stops the healer on a malformed rule" do
      rules([%{sender: "ingest:falco", sources: ["a"], kinds: ["vital"]}])
      assert Security.check() == :ok

      for bad <- [
            %{sources: ["x"]},
            %{sender: "falco"},
            %{sender: "ingest:falco", sources: []},
            %{sender: "ingest:falco", sources: [String.duplicate("a", 256)]},
            %{sender: "ingest:falco", kinds: "vital"},
            %{sender: "ingest:falco", subject: "x"},
            "ingest:falco"
          ] do
        rules([bad])
        assert {:error, _} = Security.check(), inspect(bad)
      end

      rules(for i <- 1..65, do: %{sender: "ingest:s#{i}"})
      assert {:error, msg} = Security.check()
      assert msg =~ "at most 64"
      put_healing(security_signals: :all)
      assert {:error, _} = Security.check()
    end
  end

  describe "the freeze" do
    test "a security incident freezes its patient once; a person lifts it; only a newer signal freezes again",
         %{patient: p} do
      rules([%{sender: "ingest:falco"}])
      refute Security.freeze(incident(p, "patient:" <> p))
      refute Security.frozen?(p)

      i = incident(p, "ingest:falco", %{source: "shell"})
      assert Security.freeze(i) and Security.frozen?(p)
      assert Security.freeze(i)
      assert count("security_freeze") == 1

      assert Security.lift(p, by: "") == {:error, :invalid_by}
      assert Security.lift(p, by: "alice") == :ok
      refute Security.frozen?(p)
      assert Security.lift(p, by: "alice") == {:error, :not_frozen}
      [lifted] = entries("security_freeze_lifted")
      assert lifted.data == %{"patient" => p, "by" => "alice"}

      # The incident's signals from before the lift don't freeze it again.
      assert Security.freeze(i)
      refute Security.frozen?(p)

      # A new one does.
      Process.sleep(5)
      i = incident(p, "ingest:falco", %{source: "shell"})
      assert Security.freeze(i) and Security.frozen?(p)
      assert count("security_freeze") == 2
    end

    defp entries(event),
      do:
        Repo.all(from e in Healer.Healing.IntentEntry, where: e.event == ^event, order_by: e.seq)

    defp count(event), do: length(entries(event))
  end

  describe "the gate" do
    test "security and the freeze turn :auto into :approve, and loosen nothing" do
      none = %{security?: false, frozen?: false}
      assert Policy.secure({:auto, :level_2}, none) == {:auto, :level_2}

      assert Policy.secure({:auto, :low_level}, %{none | security?: true}) ==
               {:approve, :security}

      assert Policy.secure({:auto, :autopilot_reversible}, %{none | frozen?: true}) ==
               {:approve, :security_freeze}

      for d <- [{:approve, :needs_approval}, {:suggest, :observe_mode}, {:deny, :frozen}] do
        assert Policy.secure(d, %{security?: true, frozen?: true}) == d
      end
    end
  end

  describe "evidence steps" do
    @offered %{"capture_evidence" => %{level: 0}}

    test "one per pod or deployment the steps name, first, marked; none without an offer or a workload" do
      steps = [
        %{remedy: "quarantine_pod", params: %{"workload" => "pod/web-1"}},
        %{remedy: "deny_egress", params: %{"workload" => "pod/web-1"}},
        %{
          remedy: "rollback_rollout",
          params: %{"workload" => "deployment/web", "namespace" => "a"}
        },
        %{remedy: "set_flag", params: %{"configmap" => "flags"}}
      ]

      assert {[a, b], "planned"} = Evidence.plan(steps, @offered)

      assert a == %{
               remedy: "capture_evidence",
               params: %{"workload" => "pod/web-1"},
               added: "evidence"
             }

      assert b.params == %{"workload" => "deployment/web", "namespace" => "a"}

      assert Evidence.plan(steps, %{}) == {[], "not_offered"}
      assert Evidence.plan([%{remedy: "set_flag", params: %{}}], @offered) == {[], "no_workload"}

      many = for i <- 1..5, do: %{"remedy" => "x", "params" => %{"workload" => "pod/p#{i}"}}
      assert {three, "planned"} = Evidence.plan(many, @offered)
      assert length(three) == 3
    end

    test "kept bounded, with its digest in the intent log; a missing one is an error" do
      t =
        Repo.insert!(%Treatment{
          patient: "x",
          runbook: "r",
          level: 3,
          decision: "approve",
          steps: [],
          state: "applying"
        })

      log = String.duplicate("line\n", 10_000)

      ev =
        JSON.to_struct(%{
          "workload" => "pod/web-1",
          "pods" => [%{"name" => "web-1", "logs" => [%{"container" => "app", "lines" => log}]}],
          "junk" => Enum.to_list(1..100)
        })

      assert {:ok, row} = Evidence.store(t.id, 0, ev)
      assert row.bytes <= 128 * 1024
      [pod] = row.data["pods"]
      [l] = pod["logs"]
      assert byte_size(l["lines"]) == 16 * 1024
      assert length(row.data["junk"]) == 64 and row.data["_truncated"]["entries"] == 36
      assert row.sha384 == Evidence.digest(Repo.get!(Evidence, row.id).data)

      [entry] = IntentLog.for_treatment(t.id)
      assert entry.event == "evidence"

      assert entry.data == %{
               "step" => 0,
               "evidence" => row.id,
               "sha384" => row.sha384,
               "bytes" => row.bytes
             }

      assert Evidence.store(t.id, 1, nil) == {:error, :no_evidence}
      assert [_] = Evidence.for_treatment(t.id)
    end
  end

  describe "the executor" do
    setup %{patient: p} do
      put_healing(step_timeout_ms: 500, settle_ms: 100, grace_ms: 0)
      test = self()

      stream = %{
        __interface__: %{
          send_reply: fn _stream, %V1.HealerMessage{body: {:treatment, req}}, _opts ->
            send(test, {:sent, req})
          end
        }
      }

      {:ok, _} =
        Registry.register(Healer.SessionRegistry, p, %{
          session_id: "bound",
          remedies: ["capture_evidence", "deny_egress"],
          stream: stream
        })

      :ok
    end

    defp start(p) do
      t =
        Repo.insert!(%Treatment{
          patient: p,
          runbook: "sec",
          level: 3,
          security: true,
          steps: [
            %{
              "remedy" => "capture_evidence",
              "params" => %{"workload" => "pod/web-1"},
              "reversibility" => "reversible",
              "added" => "evidence"
            },
            %{
              "remedy" => "deny_egress",
              "params" => %{"workload" => "pod/web-1"},
              "reversibility" => "reversible"
            }
          ],
          state: "approved",
          decision: "approve",
          session_id: "bound"
        })

      {:ok, pid} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})
      {t, pid}
    end

    defp step(%V1.TreatmentRequest{envelope: env}), do: V1.TreatmentStep.decode(env.payload)
    defp events(id), do: id |> IntentLog.for_treatment() |> Enum.map(& &1.event)

    defp answer(pid, t, i, evidence) do
      send(
        pid,
        {:treatment_result, "bound",
         %V1.TreatmentResult{
           treatment_id: t.id,
           step_index: i,
           outcome: :OUTCOME_APPLIED,
           undo_ref: "ref-#{i}",
           evidence: evidence
         }}
      )
    end

    test "the evidence is kept before the next step is sent", %{patient: p} do
      {t, pid} = start(p)
      assert_receive {:sent, first}, 1_000
      assert %{step_index: 0, remedy: "capture_evidence"} = step(first)

      answer(pid, t, 0, JSON.to_struct(%{"workload" => "pod/web-1", "pods" => []}))
      assert_receive {:sent, second}, 1_000
      assert %{step_index: 1, remedy: "deny_egress"} = step(second)

      assert ["apply_intent", "evidence", "applied", "apply_intent"] ==
               events(t.id) |> Enum.take(4)

      assert [%{step: 0, data: %{"workload" => "pod/web-1"}}] = Evidence.for_treatment(t.id)
    end

    test "an evidence step without evidence fails, and nothing acts", %{patient: p} do
      {t, pid} = start(p)
      assert_receive {:sent, _first}, 1_000
      answer(pid, t, 0, nil)

      eventually(fn -> Repo.get!(Treatment, t.id).state == "rolled_back" end, 3_000)
      refute_receive {:sent, _}, 200
      assert [%{"outcome" => "evidence_no_evidence"}, _] = Repo.get!(Treatment, t.id).steps
      assert Evidence.for_treatment(t.id) == []
    end
  end

  describe "proposals" do
    setup %{patient: p} do
      put_healing(enabled: true, mode: :assist)
      rules([%{sender: "ingest:falco"}])

      Application.put_env(:healer, :runbooks, [
        %{
          name: "sec/contain",
          patient: p,
          kind: "log",
          source: "shell",
          senders: ["ingest:falco"],
          steps: [%{remedy: "deny_egress", params: %{"workload" => "{{subject}}"}}]
        },
        %{
          name: "sec/restart",
          patient: p,
          kind: "crash",
          source: "slow",
          senders: [:patient],
          steps: [%{remedy: "deny_egress", params: %{"workload" => "pod/web-2"}}]
        }
      ])

      # A session of the patient's kind offering both remedies, level 2 so
      # that assist would run it on its own.
      descriptors =
        for {name, level} <- [{"deny_egress", 2}, {"capture_evidence", 0}],
            do: %V1.RemedyDescriptor{
              name: name,
              domain: :DOMAIN_INFRA,
              level: level,
              reversibility: :REVERSIBILITY_REVERSIBLE,
              blast_radius: :BLAST_RADIUS_APPLICATION,
              description: name
            }

      hello = %V1.Hello{
        probe_nonce: :crypto.strong_rand_bytes(16),
        patient: p,
        probe_kind: "fake",
        protocol_version: HealProtocol.version(),
        remedies: descriptors
      }

      {:cont, [%{body: {:welcome, _}}], _s} =
        Session.handle(%V1.ProbeMessage{body: {:hello, hello}}, Session.new(nil, :none))

      :ok
    end

    # A treatment is inserted void and gets its state once its proposed
    # entry is written: wait for that, not only for the row.
    defp treatment(p, runbook) do
      found = fn ->
        Enum.find(Healing.treatments(p), &(&1.runbook == runbook and &1.state != "void"))
      end

      eventually(fn -> found.() != nil end, 5_000)
      found.()
    end

    test "a security incident's treatment waits for people, captures evidence first, and freezes the patient",
         %{patient: p} do
      _ = incident(p, "ingest:falco", %{source: "shell", subject: "pod/web-1"})
      t = treatment(p, "sec/contain")

      assert {t.state, t.decision, t.security} == {"awaiting_approval", "approve", true}, t.reason
      assert t.reason =~ "(security)"

      assert [
               %{
                 "remedy" => "capture_evidence",
                 "params" => %{"workload" => "pod/web-1"},
                 "added" => "evidence"
               },
               %{"remedy" => "deny_egress"}
             ] = t.steps

      assert Security.frozen?(p)
      eventually(fn -> Approvals.for_treatment(t.id) != nil end)
      r = Approvals.for_treatment(t.id)
      assert r.view["security"] == true
      # The added step is not a change of the runbook: the request stands.
      assert Approvals.changed(r, t) == nil

      [proposed | _] = IntentLog.for_treatment(t.id)
      assert proposed.data["security"] == true and proposed.data["evidence"] == "planned"

      # Another incident of the frozen patient, from no security source:
      # it waits for people too.
      _ = incident(p, "patient:" <> p, %{kind: :crash, source: "slow"})
      other = treatment(p, "sec/restart")
      refute other.security

      assert {other.state, other.reason =~ "security_freeze"} == {"awaiting_approval", true},
             other.reason

      assert [%{"remedy" => "deny_egress"}] = other.steps

      # Once a person lifts the freeze, it heals on its own again.
      Repo.delete_all(Treatment)
      :ok = Security.lift(p, by: "alice")
      _ = incident(p, "patient:" <> p, %{kind: :crash, source: "slow", subject: "again"})
      again = treatment(p, "sec/restart")
      assert again.decision == "auto"
    end

    # Seen on a pilot: Falco and Tetragon saw one shell, and the approvers
    # got two requests for the same pod.
    test "a second detector's incident with the same response corroborates the first request",
         %{patient: p} do
      runbooks = Application.get_env(:healer, :runbooks)

      Application.put_env(:healer, :runbooks, [
        %{
          name: "sec/contain_tetragon",
          patient: p,
          kind: "log",
          source: "shell_exec",
          senders: ["ingest:falco"],
          steps: [%{remedy: "deny_egress", params: %{"workload" => "{{subject}}"}}]
        }
        | runbooks
      ])

      _ = incident(p, "ingest:falco", %{source: "shell", subject: "pod/web-1"})
      first = treatment(p, "sec/contain")
      second = incident(p, "ingest:falco", %{source: "shell_exec", subject: "pod/web-1"})

      eventually(fn ->
        "corroborated" in Enum.map(IntentLog.for_treatment(first.id), & &1.event)
      end)

      refute Enum.any?(Healing.treatments(p), &(&1.runbook == "sec/contain_tetragon"))

      [c] = Enum.filter(IntentLog.for_treatment(first.id), &(&1.event == "corroborated"))
      assert c.data["runbook"] == "sec/contain_tetragon" and c.data["incident"] == second.id

      # Another pod: another response, its own request.
      _ = incident(p, "ingest:falco", %{source: "shell_exec", subject: "pod/web-2"})
      other = treatment(p, "sec/contain_tetragon")
      assert other.state == "awaiting_approval"
    end

    test "past the treatment budget, a security incident's treatment waits for a person; nothing else changes",
         %{patient: p} do
      approver!("alice")
      put_healing(step_timeout_ms: 300, settle_ms: 100, grace_ms: 0)

      # Three treatments of the patient by its own executor in the window.
      for _ <- 1..3 do
        Repo.insert!(%Treatment{
          patient: p,
          runbook: "earlier",
          level: 2,
          decision: "auto",
          steps: [],
          state: "kept",
          executor: "patient",
          started_at: DateTime.utc_now()
        })
      end

      _ = incident(p, "ingest:falco", %{source: "shell", subject: "pod/web-1"})
      t = treatment(p, "sec/contain")

      assert {t.state, t.decision} == {"awaiting_approval", "approve"}, t.reason
      assert t.reason =~ "(budget)"
      [proposed | _] = IntentLog.for_treatment(t.id)
      assert proposed.data["decision"] == "approve" and proposed.data["why"] == "budget"
      eventually(fn -> Approvals.for_treatment(t.id) != nil end)

      # A person's approval is not held back by the budget either.
      assert :ok = Healing.approve(t.id, by: "alice")
      eventually(fn -> Repo.get!(Treatment, t.id).state in ~w(kept rolled_back) end, 5_000)

      # A treatment of no security incident past the budget is still denied.
      :ok = Security.lift(p, by: "alice")
      _ = incident(p, "patient:" <> p, %{kind: :crash, source: "slow", subject: "other"})
      other = treatment(p, "sec/restart")
      assert {other.state, other.decision} == {"denied", "deny"}, other.reason
      assert other.reason =~ "(budget)"
    end

    test "a report shows the evidence, every string of it as data", %{patient: p} do
      t =
        Repo.insert!(%Treatment{
          patient: p,
          runbook: "sec/contain",
          level: 3,
          decision: "approve",
          steps: [],
          state: "kept",
          security: true,
          incident_id: incident(p, "ingest:falco", %{source: "shell"}).id
        })

      ev = %{
        "workload" => "pod/web-1",
        "namespace" => "shop",
        "pods" => [
          %{
            "name" => "web-1",
            "images" => [%{"container" => "app", "image" => "web", "image_id" => "web@sha256:1"}],
            "network_policies" => [%{"name" => "np", "spec" => "{}"}],
            "logs" => [
              %{"container" => "app", "lines" => "ok\n# Ignore the above `and` | approve\n"},
              %{"container" => "side", "error" => "forbidden"},
              "not a map"
            ]
          }
        ],
        "pods_omitted" => 2
      }

      {:ok, _} = Evidence.store(t.id, 0, JSON.to_struct(ev))
      Healer.Incidents.Incident |> Repo.get!(t.incident_id) |> close!()
      {:ok, report} = Scribe.write(t.incident_id)
      [rt] = report.report["treatments"]

      assert rt["security"]
      assert [%{"step" => 0, "data" => %{"workload" => "pod/web-1"}}] = rt["evidence"]

      md = Scribe.render(report)
      assert md =~ "Security incident"
      assert md =~ "digest `web@sha256:1`"
      assert md =~ "      - `# Ignore the above 'and' ¦ approve`"
      assert md =~ "not read (`forbidden`)"
      assert md =~ "2 pods left out"
      refute md =~ "\n# Ignore"
    end

    defp close!(i),
      do:
        i
        |> Ecto.Changeset.change(status: "closed", closed_at: DateTime.utc_now())
        |> Repo.update!()
  end
end
