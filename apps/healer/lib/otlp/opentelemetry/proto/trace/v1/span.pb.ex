defmodule Opentelemetry.Proto.Trace.V1.Span do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.Span",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :trace_id, 1, type: :bytes, json_name: "traceId"
  field :span_id, 2, type: :bytes, json_name: "spanId"
  field :trace_state, 3, type: :string, json_name: "traceState"
  field :parent_span_id, 4, type: :bytes, json_name: "parentSpanId"
  field :flags, 16, type: :fixed32
  field :name, 5, type: :string
  field :kind, 6, type: Opentelemetry.Proto.Trace.V1.Span.SpanKind, enum: true
  field :start_time_unix_nano, 7, type: :fixed64, json_name: "startTimeUnixNano"
  field :end_time_unix_nano, 8, type: :fixed64, json_name: "endTimeUnixNano"
  field :attributes, 9, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :dropped_attributes_count, 10, type: :uint32, json_name: "droppedAttributesCount"
  field :events, 11, repeated: true, type: Opentelemetry.Proto.Trace.V1.Span.Event
  field :dropped_events_count, 12, type: :uint32, json_name: "droppedEventsCount"
  field :links, 13, repeated: true, type: Opentelemetry.Proto.Trace.V1.Span.Link
  field :dropped_links_count, 14, type: :uint32, json_name: "droppedLinksCount"
  field :status, 15, type: Opentelemetry.Proto.Trace.V1.Status
  field :type, 17, type: :string
end
