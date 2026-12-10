defmodule Opentelemetry.Proto.Collector.Logs.V1.ExportLogsPartialSuccess do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.collector.logs.v1.ExportLogsPartialSuccess",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :rejected_log_records, 1, type: :int64, json_name: "rejectedLogRecords"
  field :error_message, 2, type: :string, json_name: "errorMessage"
end
