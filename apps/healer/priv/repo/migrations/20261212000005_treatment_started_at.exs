defmodule Healer.Repo.Migrations.TreatmentStartedAt do
  use Ecto.Migration

  # Budgets and the cooldown count a treatment from its approval, not its
  # proposal: one approved half an hour after it was proposed still counts.
  def change do
    alter table(:treatments) do
      add :started_at, :utc_datetime_usec
    end

    create index(:treatments, [:patient, :started_at])
  end
end
