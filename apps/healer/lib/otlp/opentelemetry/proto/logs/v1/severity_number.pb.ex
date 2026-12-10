defmodule Opentelemetry.Proto.Logs.V1.SeverityNumber do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.logs.v1.SeverityNumber",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SEVERITY_NUMBER_UNSPECIFIED, 0
  field :SEVERITY_NUMBER_TRACE, 1
  field :SEVERITY_NUMBER_TRACE2, 2
  field :SEVERITY_NUMBER_TRACE3, 3
  field :SEVERITY_NUMBER_TRACE4, 4
  field :SEVERITY_NUMBER_DEBUG, 5
  field :SEVERITY_NUMBER_DEBUG2, 6
  field :SEVERITY_NUMBER_DEBUG3, 7
  field :SEVERITY_NUMBER_DEBUG4, 8
  field :SEVERITY_NUMBER_INFO, 9
  field :SEVERITY_NUMBER_INFO2, 10
  field :SEVERITY_NUMBER_INFO3, 11
  field :SEVERITY_NUMBER_INFO4, 12
  field :SEVERITY_NUMBER_WARN, 13
  field :SEVERITY_NUMBER_WARN2, 14
  field :SEVERITY_NUMBER_WARN3, 15
  field :SEVERITY_NUMBER_WARN4, 16
  field :SEVERITY_NUMBER_ERROR, 17
  field :SEVERITY_NUMBER_ERROR2, 18
  field :SEVERITY_NUMBER_ERROR3, 19
  field :SEVERITY_NUMBER_ERROR4, 20
  field :SEVERITY_NUMBER_FATAL, 21
  field :SEVERITY_NUMBER_FATAL2, 22
  field :SEVERITY_NUMBER_FATAL3, 23
  field :SEVERITY_NUMBER_FATAL4, 24
end
