defmodule Healer.Repo.Migrations.SignalEventsByKind do
  use Ecto.Migration

  # Health contracts read a patient's recent signals of one kind and source
  # (a vital's readings, a count of crashes) by time: this keeps those
  # queries to the window instead of every signal the patient ever sent.
  def change do
    create index(:signal_events, [:patient, :kind, :source, :occurred_at])
  end
end
