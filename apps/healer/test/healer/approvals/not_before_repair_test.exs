defmodule Healer.Approvals.NotBeforeRepairTest do
  @moduledoc """
  Migration 20261212220101: approvers revoked or disabled and then restored
  before the upgrade get not_before from the intent log, and so do their
  credentials that existed then. Its statements are run on rows made as the
  older code left them.
  """
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Approvals.{Approver, Approvers, Credential}
  alias Healer.Healing.IntentLog

  @moduletag :capture_log
  @path "priv/repo/migrations/20261212220101_approvals_not_before_repair.exs"

  @migration Healer.Repo.Migrations.ApprovalsNotBeforeRepair

  # Loaded already when `mix test` has just run it (ecto.migrate).
  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.compile_file(@path)
    %{migration: @migration}
  end

  defp migrate(mod), do: Enum.each(mod.statements(), &Repo.query!/1)

  defp id(name), do: "#{name}-#{System.unique_integer([:positive])}"

  defp link(approver) do
    Repo.insert!(%Credential{
      id: id("cred"),
      approver_id: approver,
      method: "oidc",
      subject: "https://idp.example|" <> id(approver)
    })
  end

  defp logged(event, approver) do
    {:ok, e} = IntentLog.append(nil, event, %{approver: approver, by: "t"})
    e.at
  end

  test "restored approvers and their links get the time of their last revoke or disable", %{
    migration: m
  } do
    [revoked, disabled, never, later] = for n <- ~w(revoked disabled never later), do: id(n)
    for a <- [revoked, disabled, never, later], do: approver!(a)
    links = Map.new([revoked, disabled, never], &{&1, link(&1)})

    # The older code: logged, then saved again, which cleared the columns;
    # not_before didn't exist.
    r_at = logged("approver_tokens_revoked", revoked)
    d_at = logged("approver_disabled", disabled)
    _ = logged("approver_tokens_revoked", later)
    for a <- [revoked, disabled], do: approver!(a)

    # A link given after the revocation, and a not_before already later.
    newer = link(revoked)
    future = DateTime.add(DateTime.utc_now(), 3600, :second)
    Repo.update_all(from(a in Approver, where: a.id == ^later), set: [not_before: future])

    migrate(m)

    assert %Approver{not_before: ^r_at, revoked_at: nil} = Repo.get!(Approver, revoked)
    assert %Approver{not_before: ^d_at, disabled_at: nil} = Repo.get!(Approver, disabled)
    assert %Approver{not_before: nil} = Repo.get!(Approver, never)
    assert %Approver{not_before: ^future} = Repo.get!(Approver, later)

    assert %Credential{not_before: ^r_at, revoked_at: nil} =
             Repo.get!(Credential, links[revoked].id)

    assert %Credential{not_before: ^d_at} = Repo.get!(Credential, links[disabled].id)
    assert %Credential{not_before: nil} = Repo.get!(Credential, links[never].id)
    assert %Credential{not_before: nil} = Repo.get!(Credential, newer.id)

    # So a token issued before the revocation no longer counts.
    refute Approvers.issued_after?(Repo.get!(Approver, revoked).not_before, 0)

    # Run again: nothing changes.
    migrate(m)
    assert %Approver{not_before: ^r_at} = Repo.get!(Approver, revoked)
  end
end
