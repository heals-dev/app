defmodule Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceResponse do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.logs.v1.ExportLogsServiceResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :partial_success, 1,
    type: Opentelemetry.Proto.Collector.Logs.V1.ExportLogsPartialSuccess,
    json_name: "partialSuccess"
end
