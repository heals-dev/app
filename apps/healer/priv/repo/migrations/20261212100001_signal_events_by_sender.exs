defmodule Healer.Repo.Migrations.SignalEventsBySender do
  use Ecto.Migration

  # Healer.Retention keeps each sender's newest rows (max_rows_per_sender):
  # it counts them by sender and finds the newest it keeps by arrival time.
  def change do
    create index(:signal_events, [:sender, :received_at, :id])
  end
end
