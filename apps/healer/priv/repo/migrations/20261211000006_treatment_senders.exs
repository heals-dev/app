defmodule Healer.Repo.Migrations.TreatmentSenders do
  use Ecto.Migration

  # Whose signals may trigger a treatment (its runbook's `senders:`), so the
  # settle-window verdict counts failures only from them and the executor,
  # not from a principal the runbook leaves out.
  def change do
    alter table(:treatments) do
      add :senders, {:array, :string}
    end
  end
end
