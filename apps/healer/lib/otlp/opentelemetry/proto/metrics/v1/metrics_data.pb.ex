defmodule Opentelemetry.Proto.Metrics.V1.MetricsData do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.MetricsData",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource_metrics, 1,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.ResourceMetrics,
    json_name: "resourceMetrics"
end
