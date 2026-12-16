defmodule Heals.V1.TreatmentResult do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.TreatmentResult",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :treatment_id, 1, type: :string, json_name: "treatmentId"
  field :step_index, 2, type: :uint32, json_name: "stepIndex"
  field :outcome, 3, type: Heals.V1.Outcome, enum: true
  field :reject_reason, 4, type: Heals.V1.RejectReason, json_name: "rejectReason", enum: true
  field :detail, 5, type: :string
  field :undo_ref, 6, type: :string, json_name: "undoRef"
  field :duration_ms, 7, type: :uint32, json_name: "durationMs"
  field :evidence, 8, type: Google.Protobuf.Struct
  field :session_id, 9, type: :string, json_name: "sessionId"
end
