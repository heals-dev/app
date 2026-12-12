defmodule Healer.Repo.Migrations.SecurityResponse do
  use Ecto.Migration

  # The security class (Healer.Healing.Security): a treatment of a security
  # incident is marked, a patient frozen for auto-heal by one is kept until
  # a person lifts it, and the evidence captured before a security treatment
  # acts is kept apart from the intent log, which holds its digest
  # (Healer.Healing.Evidence).
  def change do
    alter table(:treatments) do
      add :security, :boolean, null: false, default: false
    end

    create table(:security_freezes, primary_key: false) do
      add :patient, :string, primary_key: true
      add :incident_id, :binary_id
      add :frozen_at, :utc_datetime_usec, null: false
      add :lifted_at, :utc_datetime_usec
      add :lifted_by, :string
    end

    create table(:treatment_evidence) do
      add :treatment_id, :binary_id, null: false
      add :step, :integer, null: false
      add :data, :map, null: false
      add :sha384, :string, null: false
      add :bytes, :integer, null: false
      add :captured_at, :utc_datetime_usec, null: false
    end

    create index(:treatment_evidence, [:treatment_id, :step])
  end
end
