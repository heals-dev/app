defmodule Opentelemetry.Proto.Logs.V1.LogRecord do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.logs.v1.LogRecord",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :time_unix_nano, 1, type: :fixed64, json_name: "timeUnixNano"
  field :observed_time_unix_nano, 11, type: :fixed64, json_name: "observedTimeUnixNano"

  field :severity_number, 2,
    type: Opentelemetry.Proto.Logs.V1.SeverityNumber,
    json_name: "severityNumber",
    enum: true

  field :severity_text, 3, type: :string, json_name: "severityText"
  field :body, 5, type: Opentelemetry.Proto.Common.V1.AnyValue
  field :attributes, 6, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :dropped_attributes_count, 7, type: :uint32, json_name: "droppedAttributesCount"
  field :flags, 8, type: :fixed32
  field :trace_id, 9, type: :bytes, json_name: "traceId"
  field :span_id, 10, type: :bytes, json_name: "spanId"
  field :event_name, 12, type: :string, json_name: "eventName"
end
