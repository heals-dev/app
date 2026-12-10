defmodule Heals.V1.Welcome do
  @moduledoc false

  use Protobuf,
    full_name: "heals.v1.Welcome",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :session_id, 1, type: :string, json_name: "sessionId"
  field :server_time, 2, type: Google.Protobuf.Timestamp, json_name: "serverTime"
  field :max_batch_size, 3, type: :uint32, json_name: "maxBatchSize"
  field :heartbeat_seconds, 4, type: :uint32, json_name: "heartbeatSeconds"
  field :protocol_version, 5, type: :string, json_name: "protocolVersion"
end
