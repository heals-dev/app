defmodule Healer.Repo.Migrations.IncidentsByPatient do
  use Ecto.Migration

  # Healer.Retention keeps each patient's newest closed untreated incidents
  # (max_closed_incidents_per_patient), by first seen; the patient-filtered
  # queries on incidents (Healer.Learning.Similar) read it too.
  def change do
    create index(:incidents, [:patient, :first_seen_at])
  end
end
