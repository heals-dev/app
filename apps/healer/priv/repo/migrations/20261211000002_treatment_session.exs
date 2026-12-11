defmodule Healer.Repo.Migrations.TreatmentSession do
  use Ecto.Migration

  # The probe session a treatment is bound to: the policy decides on that
  # session's descriptors, and only that session gets the steps.
  def change do
    alter table(:treatments) do
      add :session_id, :string
    end
  end
end
