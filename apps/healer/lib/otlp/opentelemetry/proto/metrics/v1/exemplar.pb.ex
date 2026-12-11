defmodule Opentelemetry.Proto.Metrics.V1.Exemplar do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.Exemplar",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :value, 0

  field :filtered_attributes, 7,
    repeated: true,
    type: Opentelemetry.Proto.Common.V1.KeyValue,
    json_name: "filteredAttributes"

  field :time_unix_nano, 2, type: :fixed64, json_name: "timeUnixNano"
  field :as_double, 3, type: :double, json_name: "asDouble", oneof: 0
  field :as_int, 6, type: :sfixed64, json_name: "asInt", oneof: 0
  field :span_id, 4, type: :bytes, json_name: "spanId"
  field :trace_id, 5, type: :bytes, json_name: "traceId"
end
