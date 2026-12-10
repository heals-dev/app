defmodule Healer.Repo.Migrations.CreateTreatments do
  use Ecto.Migration

  def change do
    create table(:treatments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :patient, :string, null: false
      add :incident_id, references(:incidents, type: :binary_id, on_delete: :nilify_all)
      add :fingerprint, :string
      add :runbook, :string, null: false
      add :level, :integer, null: false
      # One map per step: remedy, params, and once applied, undo_ref and outcome.
      add :steps, {:array, :map}, null: false
      add :state, :string, null: false
      add :decision, :string, null: false
      add :reason, :string
      timestamps(type: :utc_datetime_usec)
    end

    create index(:treatments, [:patient, :inserted_at])
    create index(:treatments, [:fingerprint, :inserted_at])
    create index(:treatments, [:state])

    # Append-only. Each entry carries the SHA-384 of the previous one, so any
    # edit or gap shows when the chain is checked (Healer.IntentLog.verify/0).
    create table(:intent_log, primary_key: false) do
      add :seq, :bigint, primary_key: true
      add :treatment_id, :binary_id
      add :event, :string, null: false
      add :data, :map, null: false, default: %{}
      add :at, :utc_datetime_usec, null: false
      add :prev_hash, :binary, null: false
      add :hash, :binary, null: false
    end

    create index(:intent_log, [:treatment_id, :seq])
  end
end
