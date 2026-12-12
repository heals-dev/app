defmodule Healer.Repo.Migrations.ApprovalsNotBefore do
  use Ecto.Migration

  # The last revocation, kept through `save` and a new OIDC link
  # (Healer.Approvals.Approvers):
  #
  # * approvers.not_before, approver_credentials.not_before: set by revoke
  #   (and disable); an OIDC token issued at or before it is refused, and an
  #   approval given at or before it no longer counts.
  # * approval_decisions.credential: the credential an answer was given
  #   with (a personal token, a linked OIDC subject); its approval counts
  #   only while that credential is not revoked.
  def change do
    alter table(:approvers) do
      add :not_before, :utc_datetime_usec
    end

    alter table(:approver_credentials) do
      add :not_before, :utc_datetime_usec
    end

    alter table(:approval_decisions) do
      add :credential, :string
    end

    execute(
      "UPDATE approvers SET not_before = GREATEST(revoked_at, disabled_at) " <>
        "WHERE revoked_at IS NOT NULL OR disabled_at IS NOT NULL",
      "SELECT 1"
    )

    execute(
      "UPDATE approver_credentials SET not_before = revoked_at WHERE revoked_at IS NOT NULL",
      "SELECT 1"
    )
  end
end
