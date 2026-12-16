defmodule Heals.V1.HealerMessage do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.HealerMessage",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :body, 0

  field :welcome, 1, type: Heals.V1.Welcome, oneof: 0
  field :treatment, 2, type: Heals.V1.TreatmentRequest, oneof: 0
  field :query, 3, type: Heals.V1.Query, oneof: 0
  field :heartbeat, 4, type: Heals.V1.Heartbeat, oneof: 0
  field :refusal, 5, type: Heals.V1.Refusal, oneof: 0
  field :batch_ack, 6, type: Heals.V1.BatchAck, json_name: "batchAck", oneof: 0
  field :result_ack, 7, type: Heals.V1.ResultAck, json_name: "resultAck", oneof: 0
end
