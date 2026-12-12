defmodule Healer.Repo.Migrations.TreatmentNamespace do
  use Ecto.Migration

  # treatments.namespace: the namespace a runbook's plan was filled with
  # ("" for none; NULL for older rows), so a pending approval compares its
  # treatment with the runbook as filled for that namespace, not for the
  # namespace of the incident's newest signal (Healer.Approvals).
  def change do
    alter table(:treatments) do
      add :namespace, :text
    end
  end
end
