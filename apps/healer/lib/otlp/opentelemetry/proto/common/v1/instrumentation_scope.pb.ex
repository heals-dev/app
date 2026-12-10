defmodule Opentelemetry.Proto.Common.V1.InstrumentationScope do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.common.v1.InstrumentationScope",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :version, 2, type: :string
  field :attributes, 3, repeated: true, type: Opentelemetry.Proto.Common.V1.KeyValue
  field :dropped_attributes_count, 4, type: :uint32, json_name: "droppedAttributesCount"
end
