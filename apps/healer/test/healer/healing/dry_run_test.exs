defmodule Healer.Healing.DryRunTest do
  @moduledoc """
  Heal mode dry_run (M3): a treatment is planned and gated as usual, then
  recorded as what would have happened. Nothing is sent, nobody is asked,
  no grant is used, no budget counted; the cooldown holds as for any
  treatment that never ran.
  """
  use Healer.DataCase, async: false

  import Ecto.Query
  import Healer.ApprovalFixtures

  alias Healer.{Grants, Healing}
  alias Healer.Healing.{IntentEntry, Treatment}
  alias Healer.TestRemedies

  @moduletag :capture_log

  setup %{patient: p} do
    healing = Application.fetch_env!(:healer, :healing)
    runbooks = Application.get_env(:healer, :runbooks)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing, enabled: true, heal_modes: %{p => "dry_run"})
    )

    on_exit(fn ->
      Application.put_env(:healer, :healing, healing)
      Application.put_env(:healer, :runbooks, runbooks)
    end)

    :ok
  end

  defp runbook(p, remedy),
    do:
      Application.put_env(:healer, :runbooks, [
        %{
          name: "test/dry",
          patient: p,
          kind: "crash",
          source: "e2e",
          steps: [%{remedy: remedy, params: %{}}]
        }
      ])

  defp crash(p), do: {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash, source: "e2e"}))

  defp first_treatment(p) do
    eventually(fn -> match?([%{state: s} | _] when s != "void", Healing.treatments(p)) end, 5_000)
    hd(Healing.treatments(p))
  end

  defp dry(t), do: Repo.get_by!(IntentEntry, treatment_id: t.id, event: "dry_run")

  test "a fix that would need people is recorded, and nobody is asked", %{patient: p} do
    runbook(p, "risky")
    session(p, [TestRemedies.Risky])

    {:ok, g} =
      Grants.create(
        %{
          "patients" => [p],
          "remedies" => ["risky"],
          "max_level" => 3,
          "until" => DateTime.add(DateTime.utc_now(), 3600),
          "max_heals" => 2,
          "reason" => "x"
        },
        approver!("alice")
      )

    crash(p)
    t = first_treatment(p)

    assert %Treatment{state: "dry_run", decision: "approve", grant_id: nil} = t
    assert t.reason =~ "dry run: would ask 1 approver(s)"

    assert %{
             "would" => "ask 1 approver(s)",
             "valid" => true,
             "checks" => [%{"remedy" => "risky", "offered" => true}]
           } = dry(t).data

    assert Healer.Approvals.for_treatment(t.id) == nil
    assert Repo.get!(Grants.Grant, g.id).heals == 0

    proposed = Repo.get_by!(IntentEntry, treatment_id: t.id, event: "proposed")
    assert proposed.data["heal_mode"] == "dry_run"
  end

  test "a fix the gate would run on its own is recorded, not sent; the cooldown holds", %{
    patient: p
  } do
    runbook(p, "bump")
    session(p, [TestRemedies.Bump])
    crash(p)
    t = first_treatment(p)

    assert %Treatment{state: "dry_run", decision: "auto"} = t
    assert dry(t).data["would"] == "run without asking"

    refute Repo.exists?(
             from e in IntentEntry, where: e.treatment_id == ^t.id and e.event == "apply_intent"
           )

    # Another crash in the cooldown: no second dry run.
    crash(p)
    Process.sleep(300)
    assert length(Healing.treatments(p)) == 1
  end

  test "a step the probe doesn't offer is marked; a denial stays a denial", %{patient: p} do
    runbook(p, "risky")
    crash(p)
    t = first_treatment(p)
    assert t.state == "denied"

    refute Repo.exists?(
             from e in IntentEntry, where: e.treatment_id == ^t.id and e.event == "dry_run"
           )
  end
end
