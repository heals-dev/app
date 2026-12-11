defmodule Opentelemetry.Proto.Metrics.V1.AggregationTemporality do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.metrics.v1.AggregationTemporality",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :AGGREGATION_TEMPORALITY_UNSPECIFIED, 0
  field :AGGREGATION_TEMPORALITY_DELTA, 1
  field :AGGREGATION_TEMPORALITY_CUMULATIVE, 2
end
