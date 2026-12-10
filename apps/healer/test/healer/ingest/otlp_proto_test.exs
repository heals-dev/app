defmodule Healer.Ingest.OTLPProtoTest do
  @moduledoc "OTLP/HTTP with protobuf encoding, gzip, and the limits on both."
  use Healer.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Healer.Incidents
  alias Healer.Ingest.{Body, OTLP, OTLPProto, Router}

  alias Opentelemetry.Proto.Collector.Logs.V1.{
    ExportLogsServiceRequest,
    ExportLogsServiceResponse
  }

  alias Opentelemetry.Proto.Collector.Trace.V1.{
    ExportTraceServiceRequest,
    ExportTraceServiceResponse
  }

  alias Opentelemetry.Proto.Common.V1.{AnyValue, KeyValue}
  alias Opentelemetry.Proto.Logs.V1.{LogRecord, ResourceLogs, ScopeLogs}
  alias Opentelemetry.Proto.Resource.V1.Resource
  alias Opentelemetry.Proto.Trace.V1.{ResourceSpans, ScopeSpans, Span, Status}

  @moduletag :capture_log
  @trace_id <<0x4B, 0xF9, 0x2F, 0x35, 0x77, 0xB3, 0x4D, 0xA6, 0xA3, 0xCE, 0x92, 0x9D, 0x0E, 0x0E,
              0x47, 0x36>>
  @at 1_797_000_000_123_456_789

  defp kv(k, v), do: %KeyValue{key: k, value: %AnyValue{value: {:string_value, v}}}
  defp resource(p), do: %Resource{attributes: [kv("service.name", p)]}

  defp logs(p) do
    error = %LogRecord{
      time_unix_nano: @at,
      severity_number: :SEVERITY_NUMBER_ERROR,
      severity_text: "ERROR",
      body: %AnyValue{value: {:string_value, "payment failed"}},
      attributes: [kv("exception.type", "TimeoutError")],
      trace_id: @trace_id
    }

    info = %LogRecord{
      severity_number: :SEVERITY_NUMBER_INFO,
      body: %AnyValue{value: {:string_value, "ok"}}
    }

    %ExportLogsServiceRequest{
      resource_logs: [
        %ResourceLogs{resource: resource(p), scope_logs: [%ScopeLogs{log_records: [error, info]}]}
      ]
    }
  end

  defp traces(p) do
    span = %Span{
      name: "POST /pay",
      trace_id: @trace_id,
      span_id: <<1, 2, 3, 4, 5, 6, 7, 8>>,
      end_time_unix_nano: @at,
      status: %Status{code: :STATUS_CODE_ERROR, message: "upstream timeout"}
    }

    %ExportTraceServiceRequest{
      resource_spans: [
        %ResourceSpans{resource: resource(p), scope_spans: [%ScopeSpans{spans: [span]}]}
      ]
    }
  end

  defp post(path, body, headers) do
    headers
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Router.call([])
  end

  defp proto(path, body, extra \\ []),
    do: post(path, body, [{"content-type", "application/x-protobuf"} | extra])

  test "protobuf logs and traces open incidents and get the OTLP response", %{patient: p} do
    conn = proto("/v1/logs", ExportLogsServiceRequest.encode(logs(p)))
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/x-protobuf"]

    assert %ExportLogsServiceResponse{partial_success: nil} =
             ExportLogsServiceResponse.decode(conn.resp_body)

    conn = proto("/v1/traces", ExportTraceServiceRequest.encode(traces(p)))

    assert %ExportTraceServiceResponse{partial_success: nil} =
             ExportTraceServiceResponse.decode(conn.resp_body)

    by_kind = Incidents.for_patient(p) |> Map.new(&{&1.kind, &1})
    assert %{subject: "TimeoutError", signal_count: 1} = by_kind["log"]
    assert %{subject: "POST /pay"} = by_kind["telemetry"]
  end

  test "protobuf and JSON give the same signals", %{patient: p} do
    {:ok, from_proto} = OTLPProto.decode(:logs, ExportLogsServiceRequest.encode(logs(p)))
    {[signal], 1} = OTLP.logs(from_proto)

    assert signal.subject == "TimeoutError"
    assert signal.severity == :error
    assert signal.data["body"] == "payment failed"
    assert signal.data["trace_id"] == "4bf92f3577b34da6a3ce929d0e0e4736"
    assert DateTime.to_unix(signal.at, :nanosecond) == div(@at, 1000) * 1000

    {:ok, spans} = OTLPProto.decode(:traces, ExportTraceServiceRequest.encode(traces(p)))
    {[span], 0} = OTLP.traces(spans)
    assert span.data["status_message"] == "upstream timeout"
    assert span.data["trace_id"] == "4bf92f3577b34da6a3ce929d0e0e4736"
  end

  test "gzip bodies are accepted, for protobuf and JSON", %{patient: p} do
    body = :zlib.gzip(ExportLogsServiceRequest.encode(logs(p)))
    assert proto("/v1/logs", body, [{"content-encoding", "gzip"}]).status == 200

    json = %{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => p}}]
          },
          "scopeSpans" => [%{"spans" => [%{"name" => "x", "status" => %{"code" => 2}}]}]
        }
      ]
    }

    conn =
      post("/v1/traces", :zlib.gzip(Jason.encode!(json)), [
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])

    assert Jason.decode!(conn.resp_body)["accepted"] == 1
  end

  test "a gzip bomb stops at the inflate limit" do
    bomb = :zlib.gzip(:binary.copy(<<0>>, 17_000_000))
    assert byte_size(bomb) < 100_000

    conn = proto("/v1/logs", bomb, [{"content-encoding", "gzip"}])
    assert conn.status == 413
    assert conn.resp_body =~ "inflated"

    assert Body.gunzip(:zlib.gzip("small"), 100) == {:ok, "small"}
    assert Body.gunzip(:zlib.gzip(:binary.copy("a", 1000)), 100) == :too_big
    assert Body.gunzip("not gzip", 100) == :error
    truncated = binary_part(:zlib.gzip("hello world"), 0, 12)
    assert Body.gunzip(truncated, 100) == :error
  end

  test "bad bodies and encodings are refused" do
    assert proto("/v1/logs", <<255, 255, 255, 255>>).status == 400
    assert proto("/v1/logs", "x", [{"content-encoding", "gzip"}]).status == 400
    assert proto("/v1/logs", "x", [{"content-encoding", "br"}]).status == 415
    assert post("/v1/logs", "{nope", [{"content-type", "application/json"}]).status == 400
  end

  test "partial success reports what could not be stored" do
    assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: 2}} =
             ExportLogsServiceResponse.decode(OTLPProto.response(:logs, 2))

    assert %ExportTraceServiceResponse{partial_success: %{rejected_spans: 1}} =
             ExportTraceServiceResponse.decode(OTLPProto.response(:traces, 1))
  end
end
