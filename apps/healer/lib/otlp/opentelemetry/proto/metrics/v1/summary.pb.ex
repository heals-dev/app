defmodule Opentelemetry.Proto.Metrics.V1.Summary do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.Summary",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :data_points, 1,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.SummaryDataPoint,
    json_name: "dataPoints"
end
