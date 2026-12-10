defmodule Heals.V1.Signal do
  @moduledoc false

  use Protobuf, full_name: "heals.v1.Signal", protoc_gen_elixir_version: "0.17.1", syntax: :proto3

  field :id, 1, type: :string
  field :source, 2, type: :string
  field :type, 3, type: :string
  field :subject, 4, type: :string
  field :time, 5, type: Google.Protobuf.Timestamp
  field :data, 6, type: Google.Protobuf.Struct
  field :patient, 7, type: :string
  field :severity, 8, type: Heals.V1.Severity, enum: true
  field :fingerprint, 9, type: :string
end
