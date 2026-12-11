defmodule Heals.V1.Hello do
  @moduledoc false

  use Protobuf, full_name: "heals.v1.Hello", protoc_gen_elixir_version: "0.17.1", syntax: :proto3

  field :patient, 1, type: :string
  field :probe_kind, 2, type: :string, json_name: "probeKind"
  field :probe_version, 3, type: :string, json_name: "probeVersion"
  field :protocol_version, 4, type: :string, json_name: "protocolVersion"
  field :remedies, 5, repeated: true, type: Heals.V1.RemedyDescriptor
  field :vitals, 6, repeated: true, type: :string
  field :queries, 7, repeated: true, type: :string
  field :probe_nonce, 8, type: :bytes, json_name: "probeNonce"
end
