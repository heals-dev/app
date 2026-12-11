defmodule Opentelemetry.Proto.Metrics.V1.ExponentialHistogram do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.ExponentialHistogram",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :data_points, 1,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.ExponentialHistogramDataPoint,
    json_name: "dataPoints"

  field :aggregation_temporality, 2,
    type: Opentelemetry.Proto.Metrics.V1.AggregationTemporality,
    json_name: "aggregationTemporality",
    enum: true
end
