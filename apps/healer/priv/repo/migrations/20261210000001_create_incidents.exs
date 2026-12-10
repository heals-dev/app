defmodule Healer.Repo.Migrations.CreateIncidents do
  use Ecto.Migration

  def change do
    create table(:incidents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :patient, :string, null: false
      add :fingerprint, :string, null: false
      add :kind, :string, null: false
      add :source, :string, null: false
      add :subject, :string
      add :severity, :string, null: false
      add :status, :string, null: false, default: "open"
      add :signal_count, :integer, null: false, default: 0
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :closed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    # At most one open incident per patient and fingerprint.
    create unique_index(:incidents, [:patient, :fingerprint],
             where: "status = 'open'",
             name: :incidents_one_open_per_fingerprint
           )

    create index(:incidents, [:status, :last_seen_at])

    create table(:signal_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :incident_id, references(:incidents, type: :binary_id, on_delete: :delete_all),
        null: false

      add :signal_id, :string, null: false
      add :patient, :string, null: false
      add :kind, :string, null: false
      add :source, :string, null: false
      add :subject, :string
      add :severity, :string, null: false
      add :data, :map, null: false, default: %{}
      add :occurred_at, :utc_datetime_usec, null: false
      add :received_at, :utc_datetime_usec, null: false
    end

    # Probes may redeliver after a reconnect; the same signal is stored once.
    create unique_index(:signal_events, [:patient, :signal_id])
    create index(:signal_events, [:incident_id, :occurred_at])
  end
end
