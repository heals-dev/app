defmodule Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.logs.v1.ExportLogsServiceRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource_logs, 1,
    repeated: true,
    type: Opentelemetry.Proto.Logs.V1.ResourceLogs,
    json_name: "resourceLogs"
end
