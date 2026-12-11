defmodule Opentelemetry.Proto.Metrics.V1.Sum do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.Sum",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :data_points, 1,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.NumberDataPoint,
    json_name: "dataPoints"

  field :aggregation_temporality, 2,
    type: Opentelemetry.Proto.Metrics.V1.AggregationTemporality,
    json_name: "aggregationTemporality",
    enum: true

  field :is_monotonic, 3, type: :bool, json_name: "isMonotonic"
end
