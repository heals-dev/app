defmodule Healer.Approvals.MovedLinksRepairTest do
  @moduledoc """
  Migration 20261212230001: an OIDC link that moved to another approver
  after its first approver was revoked or disabled gets not_before from that
  revocation. Its statements are run on rows made as the older code left
  them.
  """
  use Healer.DataCase, async: false

  alias Healer.Approvals.{Approvers, Credential}
  alias Healer.Healing.IntentLog

  @moduletag :capture_log
  @path "priv/repo/migrations/20261212230001_approvals_moved_links_repair.exs"

  @migration Healer.Repo.Migrations.ApprovalsMovedLinksRepair

  # Loaded already when `mix test` has just run it (ecto.migrate).
  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.compile_file(@path)
    %{migration: @migration}
  end

  defp migrate(mod), do: Enum.each(mod.statements(), &Repo.query!/1)

  defp id(name), do: "#{name}-#{System.unique_integer([:positive])}"

  # The older code: a link logged, and its row made or moved.
  defp link(cred, approver) do
    {:ok, e} =
      IntentLog.append(nil, "approver_oidc_linked", %{
        approver: approver,
        credential: cred,
        by: "t"
      })

    case Repo.get(Credential, cred) do
      nil ->
        Repo.insert!(%Credential{
          id: cred,
          approver_id: approver,
          method: "oidc",
          subject: id("sub")
        })

      c ->
        c |> Ecto.Changeset.change(approver_id: approver, revoked_at: nil) |> Repo.update!()
    end

    e.at
  end

  defp logged(event, approver) do
    {:ok, e} = IntentLog.append(nil, event, %{approver: approver, by: "t"})
    e.at
  end

  test "a link moved after its approver's revocation gets that revocation's time", %{migration: m} do
    [a, b, c] = for n <- ~w(a b c), do: id(n)
    for x <- [a, b, c], do: approver!(x)
    [moved, kept, late] = for n <- ~w(moved kept late), do: id(n)

    # moved: A held it, A revoked, then it moved to B.
    _ = link(moved, a)
    revoked_at = logged("approver_tokens_revoked", a)
    _ = link(moved, b)

    # kept: moved to B before A was disabled: A's disable isn't its.
    _ = link(kept, a)
    _ = link(kept, c)
    _ = logged("approver_disabled", a)

    # late: linked to A only after A's revocation and disable.
    _ = link(late, a)

    migrate(m)

    assert %Credential{approver_id: ^b, not_before: ^revoked_at} = Repo.get!(Credential, moved)
    assert %Credential{not_before: nil} = Repo.get!(Credential, kept)
    assert %Credential{not_before: nil} = Repo.get!(Credential, late)

    # A token issued before A's revocation no longer signs in as B.
    refute Approvers.issued_after?(Repo.get!(Credential, moved).not_before, 0)

    migrate(m)
    assert %Credential{not_before: ^revoked_at} = Repo.get!(Credential, moved)
  end
end
