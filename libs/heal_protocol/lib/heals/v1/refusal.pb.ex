defmodule Heals.V1.Refusal do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.Refusal",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :reason, 1, type: :string
  field :detail, 2, type: :string
end
