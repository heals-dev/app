defmodule Healer.Repo.Migrations.ApproverRevoked do
  use Ecto.Migration

  # `revoke` stops sign-in that rests on no credential row of its own (an
  # OIDC token mapped by its verified email, a webhook relaying the
  # approver's answer) until the approver is saved again.
  def change do
    alter table(:approvers) do
      add :revoked_at, :utc_datetime_usec
    end
  end
end
