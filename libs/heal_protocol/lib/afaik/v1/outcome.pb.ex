defmodule Afaik.V1.Outcome do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "afaik.v1.Outcome",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :OUTCOME_UNSPECIFIED, 0
  field :OUTCOME_APPLIED, 1
  field :OUTCOME_ROLLED_BACK, 2
  field :OUTCOME_REJECTED, 3
  field :OUTCOME_FAILED, 4
end
