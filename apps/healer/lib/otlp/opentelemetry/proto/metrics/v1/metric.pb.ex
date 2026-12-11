defmodule Opentelemetry.Proto.Metrics.V1.Metric do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.Metric",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :data, 0

  field :name, 1, type: :string
  field :description, 2, type: :string
  field :unit, 3, type: :string
  field :gauge, 5, type: Opentelemetry.Proto.Metrics.V1.Gauge, oneof: 0
  field :sum, 7, type: Opentelemetry.Proto.Metrics.V1.Sum, oneof: 0
  field :histogram, 9, type: Opentelemetry.Proto.Metrics.V1.Histogram, oneof: 0

  field :exponential_histogram, 10,
    type: Opentelemetry.Proto.Metrics.V1.ExponentialHistogram,
    json_name: "exponentialHistogram",
    oneof: 0

  field :summary, 11, type: Opentelemetry.Proto.Metrics.V1.Summary, oneof: 0
  field :metadata, 12, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
end
