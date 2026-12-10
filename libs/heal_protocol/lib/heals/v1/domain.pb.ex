defmodule Heals.V1.Domain do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "heals.v1.Domain",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :DOMAIN_UNSPECIFIED, 0
  field :DOMAIN_APP, 1
  field :DOMAIN_INFRA, 2
  field :DOMAIN_OPS, 3
end
