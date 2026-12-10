defmodule Afaik.V1.HealerMessage do
  @moduledoc false

  use Protobuf,
    full_name: "afaik.v1.HealerMessage",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof :body, 0

  field :welcome, 1, type: Afaik.V1.Welcome, oneof: 0
  field :treatment, 2, type: Afaik.V1.TreatmentRequest, oneof: 0
  field :query, 3, type: Afaik.V1.Query, oneof: 0
  field :heartbeat, 4, type: Afaik.V1.Heartbeat, oneof: 0
  field :refusal, 5, type: Afaik.V1.Refusal, oneof: 0
end
