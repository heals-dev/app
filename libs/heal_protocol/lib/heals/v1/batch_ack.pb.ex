defmodule Heals.V1.BatchAck do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.BatchAck",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :batch_id, 1, type: :uint64, json_name: "batchId"
  field :accepted, 2, type: :uint32
  field :rejected, 3, type: :uint32
  field :retry, 4, type: :bool
end
