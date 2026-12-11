defmodule Opentelemetry.Proto.Metrics.V1.SummaryDataPoint do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.SummaryDataPoint",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :attributes, 7, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :start_time_unix_nano, 2, type: :fixed64, json_name: "startTimeUnixNano"
  field :time_unix_nano, 3, type: :fixed64, json_name: "timeUnixNano"
  field :count, 4, type: :fixed64
  field :sum, 5, type: :double

  field :quantile_values, 6,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.SummaryDataPoint.ValueAtQuantile,
    json_name: "quantileValues"

  field :flags, 8, type: :uint32
end
