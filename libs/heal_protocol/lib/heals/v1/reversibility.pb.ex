defmodule Heals.V1.Reversibility do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "heals.v1.Reversibility",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :REVERSIBILITY_UNSPECIFIED, 0
  field :REVERSIBILITY_REVERSIBLE, 1
  field :REVERSIBILITY_COMPENSATABLE, 2
  field :REVERSIBILITY_FORWARD_ONLY, 3
end
