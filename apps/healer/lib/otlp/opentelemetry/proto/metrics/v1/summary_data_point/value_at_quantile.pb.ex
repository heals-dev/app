defmodule Opentelemetry.Proto.Metrics.V1.SummaryDataPoint.ValueAtQuantile do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.SummaryDataPoint.ValueAtQuantile",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :quantile, 1, type: :double
  field :value, 2, type: :double
end
