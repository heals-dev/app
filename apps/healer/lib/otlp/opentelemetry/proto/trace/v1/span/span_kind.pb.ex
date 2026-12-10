defmodule Opentelemetry.Proto.Trace.V1.Span.SpanKind do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.trace.v1.Span.SpanKind",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SPAN_KIND_UNSPECIFIED, 0
  field :SPAN_KIND_INTERNAL, 1
  field :SPAN_KIND_SERVER, 2
  field :SPAN_KIND_CLIENT, 3
  field :SPAN_KIND_PRODUCER, 4
  field :SPAN_KIND_CONSUMER, 5
end
