defmodule Heals.V1.ResultAck do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.ResultAck",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :treatment_id, 1, type: :string, json_name: "treatmentId"
  field :step_index, 2, type: :uint32, json_name: "stepIndex"
end
