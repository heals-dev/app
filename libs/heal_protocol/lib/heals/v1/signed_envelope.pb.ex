defmodule Heals.V1.SignedEnvelope do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.SignedEnvelope",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :payload, 1, type: :bytes
  field :key_id, 2, type: :string, json_name: "keyId"
  field :signature, 3, type: :bytes
  field :algorithm, 4, type: :string
end
