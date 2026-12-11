defmodule Opentelemetry.Proto.Metrics.V1.DataPointFlags do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.metrics.v1.DataPointFlags",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :DATA_POINT_FLAGS_DO_NOT_USE, 0
  field :DATA_POINT_FLAGS_NO_RECORDED_VALUE_MASK, 1
end
