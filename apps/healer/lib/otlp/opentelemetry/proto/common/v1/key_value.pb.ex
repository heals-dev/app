defmodule Opentelemetry.Proto.Common.V1.KeyValue do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.common.v1.KeyValue",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :key, 1, type: :string
  field :value, 2, type: Opentelemetry.Proto.Common.V1.AnyValue
  field :key_strindex, 3, type: :int32, json_name: "keyStrindex"
end
