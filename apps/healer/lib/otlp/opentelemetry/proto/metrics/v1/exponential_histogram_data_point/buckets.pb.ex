defmodule Opentelemetry.Proto.Metrics.V1.ExponentialHistogramDataPoint.Buckets do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.ExponentialHistogramDataPoint.Buckets",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :offset, 1, type: :sint32
  field :bucket_counts, 2, repeated: true, type: :uint64, json_name: "bucketCounts"
end
