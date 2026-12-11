defmodule Healer.Repo.Migrations.TreatmentExecutor do
  use Ecto.Migration

  # Which kind of probe may run a treatment (its runbook's `executor:`), so a
  # treatment rebound at approval goes only to a session of that kind.
  def change do
    alter table(:treatments) do
      add :executor, :string
    end
  end
end
