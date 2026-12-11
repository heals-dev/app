defmodule Heals.V1.TreatmentStep do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.TreatmentStep",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :treatment_id, 1, type: :string, json_name: "treatmentId"
  field :step_index, 2, type: :uint32, json_name: "stepIndex"
  field :patient, 3, type: :string
  field :action, 4, type: Heals.V1.Action, enum: true
  field :remedy, 5, type: :string
  field :params, 6, type: Google.Protobuf.Struct
  field :undo_ref, 7, type: :string, json_name: "undoRef"
  field :issued_at, 8, type: Google.Protobuf.Timestamp, json_name: "issuedAt"
  field :expires_at, 9, type: Google.Protobuf.Timestamp, json_name: "expiresAt"
  field :nonce, 10, type: :bytes
  field :session_id, 11, type: :string, json_name: "sessionId"
end
