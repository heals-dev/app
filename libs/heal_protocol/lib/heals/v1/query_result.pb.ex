defmodule Heals.V1.QueryResult do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.QueryResult",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :query_id, 1, type: :string, json_name: "queryId"
  field :ok, 2, type: :bool
  field :result, 3, type: Google.Protobuf.Struct
  field :error, 4, type: :string
end
