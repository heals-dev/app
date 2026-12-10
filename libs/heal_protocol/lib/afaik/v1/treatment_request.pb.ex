defmodule Afaik.V1.TreatmentRequest do
  @moduledoc false

  use Protobuf,
    full_name: "afaik.v1.TreatmentRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :envelope, 1, type: Afaik.V1.SignedEnvelope
end
