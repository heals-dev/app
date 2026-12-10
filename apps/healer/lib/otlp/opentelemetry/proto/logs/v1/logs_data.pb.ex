defmodule Opentelemetry.Proto.Logs.V1.LogsData do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.logs.v1.LogsData",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource_logs, 1,
    repeated: true,
    type: Opentelemetry.Proto.Logs.V1.ResourceLogs,
    json_name: "resourceLogs"
end
