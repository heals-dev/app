defmodule Opentelemetry.Proto.Common.V1.ArrayValue do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.common.v1.ArrayValue",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :values, 1, repeated: true, type: Opentelemetry.Proto.Common.V1.AnyValue
end
