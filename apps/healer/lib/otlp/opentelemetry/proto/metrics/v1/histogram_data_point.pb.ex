defmodule Opentelemetry.Proto.Metrics.V1.HistogramDataPoint do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.HistogramDataPoint",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :attributes, 9, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :start_time_unix_nano, 2, type: :fixed64, json_name: "startTimeUnixNano"
  field :time_unix_nano, 3, type: :fixed64, json_name: "timeUnixNano"
  field :count, 4, type: :fixed64
  field :sum, 5, proto3_optional: true, type: :double
  field :bucket_counts, 6, repeated: true, type: :fixed64, json_name: "bucketCounts"
  field :explicit_bounds, 7, repeated: true, type: :double, json_name: "explicitBounds"
  field :exemplars, 8, repeated: true, type: Opentelemetry.Proto.Metrics.V1.Exemplar
  field :flags, 10, type: :uint32
  field :min, 11, proto3_optional: true, type: :double
  field :max, 12, proto3_optional: true, type: :double
end
