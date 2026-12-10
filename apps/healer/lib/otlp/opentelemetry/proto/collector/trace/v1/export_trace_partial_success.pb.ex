defmodule Opentelemetry.Proto.Collector.Trace.V1.ExportTracePartialSuccess do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.trace.v1.ExportTracePartialSuccess",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :rejected_spans, 1, type: :int64, json_name: "rejectedSpans"
  field :error_message, 2, type: :string, json_name: "errorMessage"
end
