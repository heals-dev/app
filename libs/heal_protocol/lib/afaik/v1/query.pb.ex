defmodule Afaik.V1.Query do
  @moduledoc false

  use Protobuf, full_name: "afaik.v1.Query", protoc_gen_elixir_version: "0.17.1", syntax: :proto3

  field :query_id, 1, type: :string, json_name: "queryId"
  field :name, 2, type: :string
  field :args, 3, type: Google.Protobuf.Struct
end
