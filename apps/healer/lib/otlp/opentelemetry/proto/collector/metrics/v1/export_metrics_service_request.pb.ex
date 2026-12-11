defmodule Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsServiceRequest do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.metrics.v1.ExportMetricsServiceRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource_metrics, 1,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.ResourceMetrics,
    json_name: "resourceMetrics"
end
