defmodule Opentelemetry.Proto.Collector.Trace.V1.ExportTraceServiceResponse do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.trace.v1.ExportTraceServiceResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :partial_success, 1,
    type: Opentelemetry.Proto.Collector.Trace.V1.ExportTracePartialSuccess,
    json_name: "partialSuccess"
end
