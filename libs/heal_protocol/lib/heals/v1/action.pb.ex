defmodule Heals.V1.Action do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "heals.v1.Action",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :ACTION_UNSPECIFIED, 0
  field :ACTION_APPLY, 1
  field :ACTION_ROLLBACK, 2
end
