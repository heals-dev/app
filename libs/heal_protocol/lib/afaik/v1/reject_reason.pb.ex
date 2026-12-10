defmodule Afaik.V1.RejectReason do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "afaik.v1.RejectReason",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :REJECT_REASON_UNSPECIFIED, 0
  field :REJECT_REASON_BAD_SIGNATURE, 1
  field :REJECT_REASON_PATIENT_MISMATCH, 2
  field :REJECT_REASON_EXPIRED, 3
  field :REJECT_REASON_REPLAY, 4
  field :REJECT_REASON_UNKNOWN_REMEDY, 5
  field :REJECT_REASON_KILL_SWITCH, 6
  field :REJECT_REASON_RATE_LIMITED, 7
  field :REJECT_REASON_INVALID_PARAMS, 8
end
