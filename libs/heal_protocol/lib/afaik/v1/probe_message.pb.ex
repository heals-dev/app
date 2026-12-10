defmodule Afaik.V1.ProbeMessage do
  @moduledoc false

  use Protobuf,
    full_name: "afaik.v1.ProbeMessage",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :body, 0

  field :hello, 1, type: Afaik.V1.Hello, oneof: 0
  field :signals, 2, type: Afaik.V1.SignalBatch, oneof: 0

  field :treatment_result, 3,
    type: Afaik.V1.TreatmentResult,
    json_name: "treatmentResult",
    oneof: 0

  field :query_result, 4, type: Afaik.V1.QueryResult, json_name: "queryResult", oneof: 0
  field :heartbeat, 5, type: Afaik.V1.Heartbeat, oneof: 0
end
