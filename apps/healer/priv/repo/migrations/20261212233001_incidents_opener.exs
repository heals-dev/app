defmodule Healer.Repo.Migrations.IncidentsOpener do
  use Ecto.Migration

  # The principal whose signal opened an incident (Healer.Triage): the
  # closed-incident bounds of Healer.Retention are shared between openers,
  # so one sender's flood of incidents evicts its own first. Incidents from
  # before have none and count as one opener. Treatments by the principal
  # charged and time: the proposal cap per principal (Healer.Healing).
  def change do
    alter table(:incidents) do
      add :opener, :text
    end

    create index(:incidents, [:opener, :first_seen_at])
    create index(:incidents, [:patient, :opener, :first_seen_at])
    create index(:treatments, [:principal, :inserted_at])
  end
end
