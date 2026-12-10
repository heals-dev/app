defmodule Healer.Healing.UnitsTest do
  @moduledoc "The pure parts of healing: policy, runbooks; and the intent log and verdicts."
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Healing.{Health, IntentEntry, IntentLog, Policy, Runbooks}
  alias Healer.Incidents.Incident

  defp d(name, level, rev),
    do: {name, %{name: String.to_atom(name), level: level, reversibility: rev}}

  defp ctx(overrides \\ %{}) do
    Map.merge(
      %{
        mode: :assist,
        kill_switch?: false,
        signer_ready?: true,
        verdict: :degraded,
        frozen?: false,
        recent_for_patient: 0,
        recent_for_fingerprint: 0,
        limits: %{per_patient: 3, per_fingerprint: 2},
        descriptors:
          Map.new([
            d("restart", 1, :forward_only),
            d("quarantine", 2, :reversible),
            d("failover", 3, :reversible),
            d("rotate", 3, :forward_only),
            d("patch", 4, :reversible)
          ])
      },
      overrides
    )
  end

  defp steps(names), do: Enum.map(names, &%{remedy: &1, params: %{}})

  describe "policy" do
    test "the guards come first, in order" do
      s = steps(["quarantine"])

      assert {:deny, :no_signing_key} =
               Policy.decide(s, ctx(%{signer_ready?: false, verdict: :unknown}))

      assert {:deny, :verdict_unknown} = Policy.decide(s, ctx(%{verdict: :unknown}))
      assert {:deny, :verdict_healthy} = Policy.decide(s, ctx(%{verdict: :healthy}))

      assert {:deny, "remedy_not_offered:nope"} =
               Policy.decide(steps(["quarantine", "nope"]), ctx())

      assert {:deny, :frozen} = Policy.decide(s, ctx(%{frozen?: true}))
      assert {:deny, :budget} = Policy.decide(s, ctx(%{recent_for_patient: 3}))
      assert {:deny, :flapping} = Policy.decide(s, ctx(%{recent_for_fingerprint: 2}))
    end

    test "the autonomy table" do
      table = [
        {:observe, ["restart"], :auto},
        {:observe, ["quarantine"], :suggest},
        {:observe, ["patch"], :deny},
        {:assist, ["quarantine", "restart"], :auto},
        {:assist, ["failover"], :approve},
        {:assist, ["rotate"], :approve},
        {:assist, ["patch"], :approve},
        {:autopilot, ["failover"], :auto},
        {:autopilot, ["rotate"], :approve},
        {:autopilot, ["patch"], :approve}
      ]

      for {mode, names, want} <- table do
        assert {^want, _} = Policy.decide(steps(names), ctx(%{mode: mode})),
               "#{mode} #{inspect(names)}"
      end
    end

    test "the kill switch drops a patient to observe" do
      assert {:suggest, _} =
               Policy.decide(steps(["quarantine"]), ctx(%{kill_switch?: true, mode: :autopilot}))
    end
  end

  describe "runbooks" do
    defp incident(attrs) do
      struct!(
        %Incident{
          patient: "pz",
          kind: "supervisor_gave_up",
          source: "Elixir.Orders.Sup",
          subject: nil
        },
        attrs
      )
    end

    test "the first match wins and params are filled from the incident" do
      rbs = [
        %{name: "other", patient: "someone", kind: "supervisor_gave_up", steps: []},
        %{
          name: "restart",
          patient: :any,
          kind: "supervisor_gave_up",
          steps: [
            %{
              remedy: "restart_child",
              params: %{"child" => "{{source}}", "who" => "{{patient}}/{{kind}}", n: 2}
            }
          ]
        }
      ]

      assert {:ok, %{name: "restart", steps: [%{remedy: "restart_child", params: params}]}} =
               Runbooks.match(incident(%{}), rbs)

      assert params == %{
               "child" => "Elixir.Orders.Sup",
               "who" => "pz/supervisor_gave_up",
               "n" => 2
             }
    end

    test "kind, source and subject must match" do
      rbs = [%{name: "x", patient: :any, kind: "crash", source: "a", steps: []}]
      assert :none = Runbooks.match(incident(%{}), rbs)
      assert :none = Runbooks.match(incident(%{kind: "crash", source: "b"}), rbs)
      assert {:ok, _} = Runbooks.match(incident(%{kind: "crash", source: "a"}), rbs)
    end
  end

  describe "intent log" do
    test "entries chain; any edit breaks verification at that entry" do
      {:ok, a} = IntentLog.append(nil, "proposed", %{steps: [%{remedy: :bump}], why: :level_2})
      {:ok, b} = IntentLog.append(nil, "applied", %{step: 0})
      assert b.seq == a.seq + 1 and b.prev_hash == a.hash
      assert :ok = IntentLog.verify()

      Repo.update_all(from(e in IntentEntry, where: e.seq == ^a.seq),
        set: [data: %{"steps" => [], "why" => "level_2"}]
      )

      assert {:error, {:broken_at, seq}} = IntentLog.verify()
      assert seq == a.seq
    end
  end

  describe "health" do
    test "unknown without a probe; degraded after a failure; healthy since", %{patient: p} do
      assert Health.verdict(p) == :unknown
      {:ok, _} = Registry.register(Healer.SessionRegistry, p, %{})
      assert Health.verdict(p) == :healthy

      {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}))
      assert Health.verdict(p) == :degraded
      assert Health.verdict(p, since: DateTime.add(DateTime.utc_now(), 1)) == :healthy
      Registry.unregister(Healer.SessionRegistry, p)
    end
  end
end
