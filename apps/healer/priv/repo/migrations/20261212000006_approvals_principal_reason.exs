defmodule Healer.Repo.Migrations.ApprovalsPrincipalReason do
  use Ecto.Migration

  # * approval_requests.principal: who opened the request's incident, for the
  #   per-sender cap on pending requests (Healer.Approvals).
  # * approval_decisions.reason: text. The code keeps up to 500 bytes, which
  #   varchar(255) refused after the intent log entry was written.
  def change do
    alter table(:approval_requests) do
      add :principal, :string
    end

    create index(:approval_requests, [:state, :principal])

    alter table(:approval_decisions) do
      modify :reason, :text, from: :string
    end
  end
end
