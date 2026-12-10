defmodule Heals.V1.SignalBatch do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.SignalBatch",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :signals, 1, repeated: true, type: Heals.V1.Signal
  field :dropped, 2, type: :uint64
  field :batch_id, 3, type: :uint64, json_name: "batchId"
end
