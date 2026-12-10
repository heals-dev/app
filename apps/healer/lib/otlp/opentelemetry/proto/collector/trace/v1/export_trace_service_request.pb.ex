defmodule Opentelemetry.Proto.Collector.Trace.V1.ExportTraceServiceRequest do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.trace.v1.ExportTraceServiceRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource_spans, 1,
    repeated: true,
    type: Opentelemetry.Proto.Trace.V1.ResourceSpans,
    json_name: "resourceSpans"
end
