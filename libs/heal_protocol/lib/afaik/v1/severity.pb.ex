defmodule Afaik.V1.Severity do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "afaik.v1.Severity",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SEVERITY_UNSPECIFIED, 0
  field :SEVERITY_DEBUG, 1
  field :SEVERITY_INFO, 2
  field :SEVERITY_WARNING, 3
  field :SEVERITY_ERROR, 4
  field :SEVERITY_CRITICAL, 5
end
