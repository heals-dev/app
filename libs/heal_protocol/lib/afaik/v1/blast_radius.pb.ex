defmodule Afaik.V1.BlastRadius do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "afaik.v1.BlastRadius",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :BLAST_RADIUS_UNSPECIFIED, 0
  field :BLAST_RADIUS_PROCESS, 1
  field :BLAST_RADIUS_SUBTREE, 2
  field :BLAST_RADIUS_APPLICATION, 3
  field :BLAST_RADIUS_NODE, 4
  field :BLAST_RADIUS_EXTERNAL, 5
end
