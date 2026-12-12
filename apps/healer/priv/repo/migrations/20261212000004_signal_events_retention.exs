defmodule Healer.Repo.Migrations.SignalEventsRetention do
  use Ecto.Migration

  # Healer.Retention deletes signals by age and keeps each patient's newest:
  # both read by arrival time.
  def change do
    create index(:signal_events, [:received_at])
    create index(:signal_events, [:patient, :received_at])
  end
end
