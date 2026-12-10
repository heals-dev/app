defmodule Heals.V1.Heartbeat do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.Heartbeat",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :at, 1, type: Google.Protobuf.Timestamp
end
