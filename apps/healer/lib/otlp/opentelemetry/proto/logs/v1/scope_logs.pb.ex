defmodule Opentelemetry.Proto.Logs.V1.ScopeLogs do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.logs.v1.ScopeLogs",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :scope, 1, type: Opentelemetry.Proto.Common.V1.InstrumentationScope

  field :log_records, 2,
    repeated: true,
    type: Opentelemetry.Proto.Logs.V1.LogRecord,
    json_name: "logRecords"

  field :schema_url, 3, type: :string, json_name: "schemaUrl"
end
