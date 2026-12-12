defmodule Healer.Approvals.LegacyRepairTest do
  @moduledoc """
  Migration 20261212210001: approvers revoked before approvers.revoked_at
  existed are revoked again from the intent log, and approvals from before
  approval_decisions.credential existed stop counting on pending requests.
  Its statements are run on rows made as the older code left them.
  """
  use Healer.DataCase, async: false

  import Healer.ApprovalFixtures

  alias Healer.Approvals
  alias Healer.Approvals.{Approver, Approvers, Decision, Request}
  alias Healer.Healing.IntentLog
  alias Healer.TestRemedies

  @moduletag :capture_log
  @path "priv/repo/migrations/20261212210001_approvals_legacy_repair.exs"

  @migration Healer.Repo.Migrations.ApprovalsLegacyRepair

  # Loaded already when `mix test` has just run it (ecto.migrate).
  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.compile_file(@path)
    %{migration: @migration}
  end

  defp migrate(mod), do: Enum.each(mod.statements(), &Repo.query!/1)

  defp id(name), do: "#{name}-#{System.unique_integer([:positive])}"

  test "an approver revoked before the column existed is revoked again", %{migration: m} do
    old = id("old")
    restored = id("restored")
    current = id("current")

    for a <- [old, restored, current], do: approver!(a)

    # The older revoke: logged, but nothing on the approver row.
    for a <- [old, restored],
        do: {:ok, _} = IntentLog.append(nil, "approver_tokens_revoked", %{approver: a, by: "t"})

    approver!(restored)
    :ok = Approvers.revoke(current, by: "t")
    revoked_at = Repo.get!(Approver, current).revoked_at
    assert Approvers.unrevoked(old)

    migrate(m)

    assert nil == Approvers.unrevoked(old)
    assert %Approver{revoked_at: %DateTime{} = at, not_before: at} = Repo.get!(Approver, old)
    assert Approvers.unrevoked(restored)
    assert Repo.get!(Approver, current).revoked_at == revoked_at

    # save lifts it, as for any revoke.
    approver!(old)
    assert Approvers.unrevoked(old)
  end

  test "approvals with no credential from before it was kept stop counting", %{
    migration: m,
    patient: p
  } do
    for a <- ~w(alice bob carol), do: approver!(a)
    {_t, r} = waiting(p, TestRemedies.Purge)
    assert r.required == 2

    %{rows: [[migrated]]} =
      Repo.query!("SELECT inserted_at FROM schema_migrations WHERE version = 20261212000007")

    before =
      migrated
      |> DateTime.from_naive!("Etc/UTC")
      |> DateTime.add(-3_600_000_000, :microsecond)

    decision = fn approver, channel, at, credential ->
      Repo.insert!(%Decision{
        request_id: r.id,
        approver_id: approver,
        decision: "approve",
        channel: channel,
        relayed: false,
        credential: credential,
        at: at
      })
    end

    decision.("alice", "api", before, nil)
    decision.("bob", "iex", before, nil)

    migrate(m)

    # alice's legacy token approval is void; bob's in the shell stays.
    assert %{"remaining" => 1} = Approvals.present(Repo.get!(Request, r.id))
    assert %Decision{credential: "legacy"} = Repo.get_by!(Decision, approver_id: "alice")
    assert %Decision{credential: nil} = Repo.get_by!(Decision, approver_id: "bob")

    # One given since by OIDC email (no credential row: "email") is kept.
    decision.("carol", "api", DateTime.utc_now(), "email")
    migrate(m)
    assert %{"remaining" => 0} = Approvals.present(Repo.get!(Request, r.id))
  end

  test "an API approval with no credential, recorded by an older healer after the migration, doesn't count",
       %{migration: m, patient: p} do
    for a <- ~w(alice bob), do: approver!(a)
    {_t, r} = waiting(p, TestRemedies.Purge)

    # The older process, still serving while the migrations ran, leaves the
    # new column NULL: the repair doesn't see it (after its time).
    for {a, channel} <- [{"alice", "api"}, {"bob", "iex"}] do
      Repo.insert!(%Decision{
        request_id: r.id,
        approver_id: a,
        decision: "approve",
        channel: channel,
        relayed: false,
        at: DateTime.utc_now()
      })
    end

    migrate(m)
    assert %Decision{credential: nil} = Repo.get_by!(Decision, approver_id: "alice")

    # Only bob's (the shell has no credential by design) counts.
    assert %{"remaining" => 1} = Approvals.present(Repo.get!(Request, r.id))
  end
end
