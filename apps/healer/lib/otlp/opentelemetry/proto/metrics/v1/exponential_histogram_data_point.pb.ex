defmodule Opentelemetry.Proto.Metrics.V1.ExponentialHistogramDataPoint do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.ExponentialHistogramDataPoint",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :attributes, 1, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :start_time_unix_nano, 2, type: :fixed64, json_name: "startTimeUnixNano"
  field :time_unix_nano, 3, type: :fixed64, json_name: "timeUnixNano"
  field :count, 4, type: :fixed64
  field :sum, 5, proto3_optional: true, type: :double
  field :scale, 6, type: :sint32
  field :zero_count, 7, type: :fixed64, json_name: "zeroCount"
  field :positive, 8, type: Opentelemetry.Proto.Metrics.V1.ExponentialHistogramDataPoint.Buckets
  field :negative, 9, type: Opentelemetry.Proto.Metrics.V1.ExponentialHistogramDataPoint.Buckets
  field :flags, 10, type: :uint32
  field :exemplars, 11, repeated: true, type: Opentelemetry.Proto.Metrics.V1.Exemplar
  field :min, 12, proto3_optional: true, type: :double
  field :max, 13, proto3_optional: true, type: :double
  field :zero_threshold, 14, type: :double, json_name: "zeroThreshold"
end
