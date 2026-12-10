defmodule Opentelemetry.Proto.Logs.V1.LogRecordFlags do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.logs.v1.LogRecordFlags",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :LOG_RECORD_FLAGS_DO_NOT_USE, 0
  field :LOG_RECORD_FLAGS_TRACE_FLAGS_MASK, 255
end
