defmodule Opentelemetry.Proto.Logs.V1.ResourceLogs do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.logs.v1.ResourceLogs",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource, 1, type: Opentelemetry.Proto.Resource.V1.Resource

  field :scope_logs, 2,
    repeated: true,
    type: Opentelemetry.Proto.Logs.V1.ScopeLogs,
    json_name: "scopeLogs"

  field :schema_url, 3, type: :string, json_name: "schemaUrl"
end
