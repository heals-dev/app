defmodule Opentelemetry.Proto.Trace.V1.SpanFlags do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "opentelemetry.proto.trace.v1.SpanFlags",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SPAN_FLAGS_DO_NOT_USE, 0
  field :SPAN_FLAGS_TRACE_FLAGS_MASK, 255
  field :SPAN_FLAGS_CONTEXT_HAS_IS_REMOTE_MASK, 256
  field :SPAN_FLAGS_CONTEXT_IS_REMOTE_MASK, 512
end
