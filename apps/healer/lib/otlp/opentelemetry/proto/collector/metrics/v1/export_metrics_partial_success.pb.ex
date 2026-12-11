defmodule Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsPartialSuccess do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.metrics.v1.ExportMetricsPartialSuccess",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :rejected_data_points, 1, type: :int64, json_name: "rejectedDataPoints"
  field :error_message, 2, type: :string, json_name: "errorMessage"
end
