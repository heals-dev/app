defmodule Opentelemetry.Proto.Trace.V1.ScopeSpans do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.ScopeSpans",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :scope, 1, type: Opentelemetry.Proto.Common.V1.InstrumentationScope
  field :spans, 2, repeated: true, type: Opentelemetry.Proto.Trace.V1.Span
  field :schema_url, 3, type: :string, json_name: "schemaUrl"
end
