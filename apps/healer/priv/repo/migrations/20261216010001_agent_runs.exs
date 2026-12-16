defmodule Healer.Repo.Migrations.AgentRuns do
  use Ecto.Migration

  # Phase 3 agents (Healer.Agents.Runner): each run of an agent on an
  # incident, with its model, usage, cost, time and output, and in shadow
  # mode how it compared with what people did.
  def change do
    create table(:agent_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :incident_id, :binary_id, null: false
      add :patient, :string, null: false
      add :agent, :string, null: false
      add :role, :string, null: false
      add :mode, :string, null: false
      add :model, :string, null: false
      add :status, :string, null: false
      add :error, :string
      add :output, :map
      add :input_tokens, :integer, null: false, default: 0
      add :output_tokens, :integer, null: false, default: 0
      add :tool_calls, :integer, null: false, default: 0
      add :cost_usd, :float, null: false, default: 0.0
      add :wall_ms, :integer, null: false, default: 0
      add :treatment_id, :binary_id
      add :comparison, :map
      timestamps(type: :utc_datetime_usec)
    end

    create index(:agent_runs, [:incident_id])
    create index(:agent_runs, [:inserted_at])
  end
end
