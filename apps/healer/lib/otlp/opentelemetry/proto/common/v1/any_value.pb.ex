defmodule Opentelemetry.Proto.Common.V1.AnyValue do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.common.v1.AnyValue",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :value, 0

  field :string_value, 1, type: :string, json_name: "stringValue", oneof: 0
  field :bool_value, 2, type: :bool, json_name: "boolValue", oneof: 0
  field :int_value, 3, type: :int64, json_name: "intValue", oneof: 0
  field :double_value, 4, type: :double, json_name: "doubleValue", oneof: 0

  field :array_value, 5,
    type: Opentelemetry.Proto.Common.V1.ArrayValue,
    json_name: "arrayValue",
    oneof: 0

  field :kvlist_value, 6,
    type: Opentelemetry.Proto.Common.V1.KeyValueList,
    json_name: "kvlistValue",
    oneof: 0

  field :bytes_value, 7, type: :bytes, json_name: "bytesValue", oneof: 0
  field :string_value_strindex, 8, type: :int32, json_name: "stringValueStrindex", oneof: 0
end
