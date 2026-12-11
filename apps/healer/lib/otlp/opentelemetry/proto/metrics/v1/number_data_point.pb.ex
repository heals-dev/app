defmodule Opentelemetry.Proto.Metrics.V1.NumberDataPoint do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.NumberDataPoint",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :value, 0

  field :attributes, 7, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :start_time_unix_nano, 2, type: :fixed64, json_name: "startTimeUnixNano"
  field :time_unix_nano, 3, type: :fixed64, json_name: "timeUnixNano"
  field :as_double, 4, type: :double, json_name: "asDouble", oneof: 0
  field :as_int, 6, type: :sfixed64, json_name: "asInt", oneof: 0
  field :exemplars, 5, repeated: true, type: Opentelemetry.Proto.Metrics.V1.Exemplar
  field :flags, 8, type: :uint32
end
