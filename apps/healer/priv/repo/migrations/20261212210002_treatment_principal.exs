defmodule Healer.Repo.Migrations.TreatmentPrincipal do
  use Ecto.Migration

  # The sender a runbook's proposal is charged to: the proposal cap per
  # patient and executor is shared fairly between them (Healer.Healing).
  def change do
    alter table(:treatments) do
      add :principal, :string
    end
  end
end
