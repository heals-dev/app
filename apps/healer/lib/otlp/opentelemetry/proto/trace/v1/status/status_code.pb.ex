defmodule Opentelemetry.Proto.Trace.V1.Status.StatusCode do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.trace.v1.Status.StatusCode",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :STATUS_CODE_UNSET, 0
  field :STATUS_CODE_OK, 1
  field :STATUS_CODE_ERROR, 2
end
