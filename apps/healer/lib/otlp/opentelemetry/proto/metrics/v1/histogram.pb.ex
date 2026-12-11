defmodule Opentelemetry.Proto.Metrics.V1.Histogram do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.Histogram",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :data_points, 1,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.HistogramDataPoint,
    json_name: "dataPoints"

  field :aggregation_temporality, 2,
    type: Opentelemetry.Proto.Metrics.V1.AggregationTemporality,
    json_name: "aggregationTemporality",
    enum: true
end
