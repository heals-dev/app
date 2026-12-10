defmodule Opentelemetry.Proto.Common.V1.EntityRef do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.common.v1.EntityRef",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :schema_url, 1, type: :string, json_name: "schemaUrl"
  field :type, 2, type: :string
  field :id_keys, 3, repeated: true, type: :string, json_name: "idKeys"
  field :description_keys, 4, repeated: true, type: :string, json_name: "descriptionKeys"
end
