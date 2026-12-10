defmodule Heals.V1.RemedyDescriptor do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.RemedyDescriptor",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :domain, 2, type: Heals.V1.Domain, enum: true
  field :level, 3, type: :uint32
  field :reversibility, 4, type: Heals.V1.Reversibility, enum: true
  field :blast_radius, 5, type: Heals.V1.BlastRadius, json_name: "blastRadius", enum: true
  field :description, 6, type: :string
  field :params_schema, 7, type: :string, json_name: "paramsSchema"
end
