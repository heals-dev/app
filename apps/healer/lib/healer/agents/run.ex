defmodule Healer.Agents.Run do
  @moduledoc "One run of an agent on an incident (`Healer.Agents.Runner`)."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}

  schema "agent_runs" do
    field :incident_id, :binary_id
    field :patient, :string
    field :agent, :string
    field :role, :string
    field :mode, :string
    field :model, :string
    field :status, :string
    field :error, :string
    field :output, :map
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :tool_calls, :integer, default: 0
    field :cost_usd, :float, default: 0.0
    field :wall_ms, :integer, default: 0
    field :treatment_id, :binary_id
    field :comparison, :map
    timestamps(type: :utc_datetime_usec)
  end
end
