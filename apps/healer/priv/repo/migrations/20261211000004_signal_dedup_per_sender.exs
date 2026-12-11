defmodule Healer.Repo.Migrations.SignalDedupPerSender do
  use Ecto.Migration

  # A signal id is unique per sender (the principal that sent it), not per
  # patient alone: one sender can't claim another's ids and have its signals
  # dropped as redeliveries. Rows from before have sender "".
  def change do
    alter table(:signal_events) do
      add :sender, :string, null: false, default: ""
    end

    create unique_index(:signal_events, [:patient, :sender, :signal_id])
    drop unique_index(:signal_events, [:patient, :signal_id])
  end
end
