defmodule Opentelemetry.Proto.Trace.V1.Span.Link do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.Span.Link",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :trace_id, 1, type: :bytes, json_name: "traceId"
  field :span_id, 2, type: :bytes, json_name: "spanId"
  field :trace_state, 3, type: :string, json_name: "traceState"
  field :attributes, 4, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :dropped_attributes_count, 5, type: :uint32, json_name: "droppedAttributesCount"
  field :flags, 6, type: :fixed32
end
