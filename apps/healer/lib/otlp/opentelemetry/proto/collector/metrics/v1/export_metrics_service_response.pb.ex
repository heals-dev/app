defmodule Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsServiceResponse do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.metrics.v1.ExportMetricsServiceResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :partial_success, 1,
    type: Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsPartialSuccess,
    json_name: "partialSuccess"
end
