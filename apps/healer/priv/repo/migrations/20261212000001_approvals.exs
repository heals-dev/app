defmodule Healer.Repo.Migrations.Approvals do
  use Ecto.Migration

  # Approvals that reach people (Healer.Approvals). Additive only.
  #
  # * approval_requests: one per treatment that waits for people, bound to the
  #   exact steps (steps_hash); pending | approved | denied | expired | void.
  # * approval_decisions: who approved or denied, through which channel; one
  #   per approver and request.
  # * approvers: named people with roles per patient glob; credentials are
  #   their ways to sign in (personal tokens now, stored as PBKDF2 hashes;
  #   an OIDC subject later).
  # * approval_nonces: webhook callback nonces, so a signed answer is used once.
  def change do
    create table(:approval_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :treatment_id, :binary_id, null: false
      add :patient, :string, null: false
      add :incident_id, :binary_id
      add :steps_hash, :string, null: false
      add :state, :string, null: false, default: "pending"
      add :required, :integer, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :proposed_by, :string
      add :view, :map, null: false
      add :reason, :string
      add :decided_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:approval_requests, [:treatment_id])
    create index(:approval_requests, [:state, :patient])
    create index(:approval_requests, [:state, :expires_at])

    create table(:approval_decisions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :request_id, :binary_id, null: false
      add :approver_id, :string, null: false
      add :decision, :string, null: false
      add :reason, :string
      add :channel, :string, null: false
      add :relayed, :boolean, null: false, default: false
      add :at, :utc_datetime_usec, null: false
    end

    create unique_index(:approval_decisions, [:request_id, :approver_id])

    create table(:approvers, primary_key: false) do
      add :id, :string, primary_key: true
      add :name, :string, null: false
      add :roles, {:array, :map}, null: false, default: []
      add :relays, {:array, :string}, null: false, default: []
      add :disabled_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create table(:approver_credentials, primary_key: false) do
      add :id, :string, primary_key: true
      add :approver_id, :string, null: false
      add :method, :string, null: false
      add :subject, :string
      add :hash, :binary
      add :salt, :binary
      add :iterations, :integer
      add :revoked_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:approver_credentials, [:approver_id])
    create unique_index(:approver_credentials, [:method, :subject], where: "subject IS NOT NULL")

    create table(:approval_nonces, primary_key: false) do
      add :webhook, :string, primary_key: true
      add :nonce, :string, primary_key: true
      add :expires_at, :utc_datetime_usec, null: false
    end

    create index(:approval_nonces, [:expires_at])
  end
end
