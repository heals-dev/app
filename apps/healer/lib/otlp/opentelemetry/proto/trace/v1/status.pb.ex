defmodule Opentelemetry.Proto.Trace.V1.Status do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.Status",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :message, 2, type: :string
  field :code, 3, type: Opentelemetry.Proto.Trace.V1.Status.StatusCode, enum: true
end
