defmodule Opentelemetry.Proto.Trace.V1.Span.Event do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.Span.Event",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :time_unix_nano, 1, type: :fixed64, json_name: "timeUnixNano"
  field :name, 2, type: :string
  field :attributes, 3, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :dropped_attributes_count, 4, type: :uint32, json_name: "droppedAttributesCount"
end
