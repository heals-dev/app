defmodule Opentelemetry.Proto.Trace.V1.TracesData do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.TracesData",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource_spans, 1,
    repeated: true,
    type: Opentelemetry.Proto.Trace.V1.ResourceSpans,
    json_name: "resourceSpans"
end
