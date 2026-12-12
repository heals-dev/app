defmodule Healer.Ingest.OTLPProtoTest do
  @moduledoc "OTLP/HTTP with protobuf encoding, gzip, and the limits on both."
  use Healer.DataCase, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Healer.Incidents
  alias Healer.Ingest.{Body, Limits, OTLP, OTLPProto, Router, Throttle}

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

  # The tests assert log lines that a sender's log budget bounds: each starts
  # with a full budget, whatever earlier tests logged as the same sender.
  setup do
    Throttle.reset()
    on_exit(&Throttle.reset/0)
  end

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
    |> Enum.reduce(%{conn(:post, path, body) | host: "localhost"}, fn {k, v}, c ->
      put_req_header(c, k, v)
    end)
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

  test "the inflate limit is 4 MB: a gzip body just over it is refused" do
    bomb = :zlib.gzip(:binary.copy(<<0>>, 4_100_000))
    assert byte_size(bomb) < 50_000
    # Logged with the sender, within its log budget, like any refused export.
    log =
      capture_log(fn ->
        conn = proto("/v1/logs", bomb, [{"content-encoding", "gzip"}])
        assert conn.status == 413
        assert conn.resp_body =~ "4000000 bytes once inflated"
      end)

    assert log =~
             "ingest: OTLP logs from ingest:loopback: export refused (413): " <>
               "body over 4000000 bytes once inflated"
  end

  test "an OTLP protobuf with too many records is cut before it is decoded", %{patient: p} do
    record = %LogRecord{
      severity_number: :SEVERITY_NUMBER_ERROR,
      body: %AnyValue{value: {:string_value, "x"}}
    }

    many = %ExportLogsServiceRequest{
      resource_logs: [
        %ResourceLogs{
          resource: resource(p),
          scope_logs: [%ScopeLogs{log_records: List.duplicate(record, 10_001)}]
        }
      ]
    }

    # 10,003 items: the last three records are left out, the rest decoded.
    body = :zlib.gzip(ExportLogsServiceRequest.encode(many))
    conn = proto("/v1/logs", body, [{"content-encoding", "gzip"}])
    assert conn.status == 200

    assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: rejected}} =
             ExportLogsServiceResponse.decode(conn.resp_body)

    assert rejected >= 3
    assert [%{signal_count: count}] = Incidents.for_patient(p)
    assert count == 10_001 - rejected

    assert {:ok, _, 0} = Limits.check_otlp(:logs, ExportLogsServiceRequest.encode(logs(p)))
    assert :error = Limits.check_otlp(:logs, <<0xFF, 0xFF, 0xFF>>)
  end

  test "a record nested too deep is left out; the export's other records count", %{patient: p} do
    deep =
      Enum.reduce(1..12, %AnyValue{value: {:string_value, "x"}}, fn _, v ->
        %AnyValue{
          value:
            {:kvlist_value,
             %Opentelemetry.Proto.Common.V1.KeyValueList{values: [%KeyValue{key: "k", value: v}]}}
        }
      end)

    bad = %LogRecord{severity_number: :SEVERITY_NUMBER_ERROR, body: deep}

    shared = %ExportLogsServiceRequest{
      resource_logs: [
        %ResourceLogs{
          resource: resource(p <> "-bad"),
          scope_logs: [%ScopeLogs{log_records: [bad]}]
        }
        | logs(p).resource_logs
      ]
    }

    log =
      capture_log(fn ->
        conn = proto("/v1/logs", ExportLogsServiceRequest.encode(shared))
        assert conn.status == 200

        assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: 1}} =
                 ExportLogsServiceResponse.decode(conn.resp_body)
      end)

    assert log =~ "ingest: OTLP logs from ingest:loopback: 1 records past a limit left out"
    assert [%{subject: "TimeoutError"}] = Incidents.for_patient(p)

    # A refused export is logged, naming its sender.
    log = capture_log(fn -> assert proto("/v1/logs", <<0xFF, 0xFF>>).status == 400 end)
    assert log =~ "ingest: OTLP logs from ingest:loopback: export refused (400)"
  end

  test "one app's records past the totals don't refuse the others in a collector's export",
       %{patient: p} do
    tiny = %LogRecord{severity_number: :SEVERITY_NUMBER_INFO}

    flood = %ResourceLogs{
      resource: resource(p <> "-flood"),
      scope_logs: [%ScopeLogs{log_records: List.duplicate(tiny, 10_000)}]
    }

    shared = %ExportLogsServiceRequest{resource_logs: [flood | logs(p).resource_logs]}

    conn =
      proto("/v1/logs", :zlib.gzip(ExportLogsServiceRequest.encode(shared)), [
        {"content-encoding", "gzip"}
      ])

    assert conn.status == 200

    # The flood's last records are left out (its share is what the other
    # resource doesn't need); the other app's error opens its incident.
    assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: rejected}} =
             ExportLogsServiceResponse.decode(conn.resp_body)

    assert rejected >= 6
    assert [%{subject: "TimeoutError"}] = Incidents.for_patient(p)
  end

  test "one app's records far past the totals don't refuse the others either",
       %{patient: p} do
    # Past four times the item total (40,000), then the element total
    # (400,000): empty records in several scopes, none past the per-record
    # bound, around the other app's resource, in well under 4 MB.
    tiny = %LogRecord{}
    scopes = List.duplicate(%ScopeLogs{log_records: List.duplicate(tiny, 8_001)}, 3)
    flood = %ResourceLogs{resource: resource(p <> "-flood"), scope_logs: scopes}

    wide = %LogRecord{attributes: List.duplicate(%KeyValue{}, 100)}
    scopes = List.duplicate(%ScopeLogs{log_records: List.duplicate(wide, 1_000)}, 3)
    wide_flood = %ResourceLogs{resource: resource(p <> "-wide"), scope_logs: scopes}

    for flood <- [flood, wide_flood] do
      shared = %ExportLogsServiceRequest{
        resource_logs: [flood | logs(p).resource_logs] ++ [flood]
      }

      body = ExportLogsServiceRequest.encode(shared)
      assert byte_size(body) < 4_000_000

      conn = proto("/v1/logs", :zlib.gzip(body), [{"content-encoding", "gzip"}])
      assert conn.status == 200

      assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: rejected}} =
               ExportLogsServiceResponse.decode(conn.resp_body)

      assert rejected > 0
      assert [%{subject: "TimeoutError"}] = Incidents.for_patient(p)
    end
  end

  test "one app's many resources share its own part of the totals, not the others'",
       %{patient: p} do
    # 5,000 resources of one record each (15,000 items) and the victim's
    # one: shared per resource, each would get 1 item and the victim's
    # records would go.
    tiny = %ResourceLogs{
      resource: resource(p <> "-flood"),
      scope_logs: [%ScopeLogs{log_records: [%LogRecord{severity_number: :SEVERITY_NUMBER_INFO}]}]
    }

    shared = %ExportLogsServiceRequest{
      resource_logs: List.duplicate(tiny, 5_000) ++ logs(p).resource_logs
    }

    conn =
      proto("/v1/logs", :zlib.gzip(ExportLogsServiceRequest.encode(shared)), [
        {"content-encoding", "gzip"}
      ])

    assert conn.status == 200
    assert [%{subject: "TimeoutError"}] = Incidents.for_patient(p)
  end

  test "resources are shared by patient, as OTLP reads it on the wire" do
    enc = fn attrs ->
      ResourceLogs.encode(%ResourceLogs{resource: %Resource{attributes: attrs}})
    end

    int = %KeyValue{key: "service.name", value: %AnyValue{value: {:int_value, 7}}}

    assert Limits.patient(enc.([kv("service.name", "a")]), :any) == "a"
    assert Limits.patient(enc.([kv("service.name", "a"), kv("heals.patient", "b")]), :any) == "b"

    assert Limits.patient(enc.([kv("heals.patient", "b"), kv("heals.patient", "c")]), :any) ==
             :invalid

    assert Limits.patient(
             enc.([kv("heals.patient", "b"), kv("service.name", "s"), kv("service.name", "s")]),
             :any
           ) == :invalid

    assert Limits.patient(enc.([kv("heals.patient", "b")]), ["a"]) == :not_allowed
    assert Limits.patient(enc.([kv("heals.patient", "a")]), ["a"]) == "a"
    assert Limits.patient(enc.([kv("other", "a")]), :any) == nil
    assert Limits.patient(enc.([int]), :any) == nil
    assert Limits.patient(<<0x0A, 5, 1>>, :any) == :invalid
  end

  test "a resource naming its patient or service twice is skipped, JSON or protobuf",
       %{patient: p} do
    victim = p <> "-victim"

    for attrs <- [
          [kv("heals.patient", p), kv("heals.patient", victim)],
          [kv("service.name", p), kv("service.name", victim)],
          [kv("heals.patient", victim), kv("service.name", p), kv("service.name", p)]
        ] do
      req = %{
        logs(p)
        | resource_logs: [%{hd(logs(p).resource_logs) | resource: %Resource{attributes: attrs}}]
      }

      conn = proto("/v1/logs", ExportLogsServiceRequest.encode(req))
      assert conn.status == 200

      json =
        attrs
        |> Enum.map(&%{"key" => &1.key, "value" => %{"stringValue" => elem(&1.value.value, 1)}})
        |> then(fn list ->
          %{
            "resourceLogs" => [
              %{
                "resource" => %{"attributes" => list},
                "scopeLogs" => [%{"logRecords" => [%{"severityNumber" => 17}]}]
              }
            ]
          }
        end)

      conn = post("/v1/logs", Jason.encode!(json), [{"content-type", "application/json"}])
      assert %{"accepted" => 0, "skipped" => 1} = Jason.decode!(conn.resp_body)

      metric = %{
        "resourceMetrics" => [
          %{
            "resource" => json["resourceLogs"] |> hd() |> Map.get("resource"),
            "scopeMetrics" => [
              %{"metrics" => [%{"name" => "m", "gauge" => %{"dataPoints" => [%{"asInt" => 1}]}}]}
            ]
          }
        ]
      }

      assert {[], 1} = OTLP.metrics(metric)
    end

    assert Incidents.for_patient(victim) == []
    assert Incidents.for_patient(p) == []
  end

  test "a string that isn't UTF-8 leaves out its record, not the export", %{patient: p} do
    bad = %LogRecord{
      severity_number: :SEVERITY_NUMBER_ERROR,
      body: %AnyValue{value: {:string_value, "INVALID!"}}
    }

    other = %ResourceLogs{
      resource: resource(p <> "-bad"),
      scope_logs: [%ScopeLogs{log_records: [bad]}]
    }

    body =
      %ExportLogsServiceRequest{resource_logs: [other | logs(p).resource_logs]}
      |> ExportLogsServiceRequest.encode()
      |> :binary.replace("INVALID!", <<0xFF, 0xFE, "INVALI">>)

    conn = proto("/v1/logs", body)
    assert conn.status == 200

    assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: 1}} =
             ExportLogsServiceResponse.decode(conn.resp_body)

    assert [%{subject: "TimeoutError"}] = Incidents.for_patient(p)
  end

  # A length-delimited field.
  defp ld(num, bin), do: <<num * 8 + 2>> <> varint(byte_size(bin)) <> bin
  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<128 + rem(n, 128)>> <> varint(div(n, 128))

  test "a known field of the wrong wire type leaves out its record or span, not the export",
       %{patient: p} do
    # A log record whose severity (an enum, a varint) comes as 8 bytes, and
    # a span whose status (a message) comes as a varint, each in another
    # app's resource of a collector's export.
    record = LogRecord.encode(%LogRecord{severity_number: :SEVERITY_NUMBER_ERROR})
    bad_record = record <> <<2 * 8 + 1, 0::64>>
    bad_span = Span.encode(%Span{name: "x"}) <> <<15 * 8 + 0, 1>>
    other = Resource.encode(resource(p <> "-bad"))

    logs =
      ld(1, ld(1, other) <> ld(2, ld(2, bad_record))) <> ExportLogsServiceRequest.encode(logs(p))

    spans =
      ld(1, ld(1, other) <> ld(2, ld(2, bad_span))) <> ExportTraceServiceRequest.encode(traces(p))

    assert_raise Protobuf.DecodeError, fn -> ExportLogsServiceRequest.decode(logs) end
    assert_raise Protobuf.DecodeError, fn -> ExportTraceServiceRequest.decode(spans) end

    conn = proto("/v1/logs", logs)
    assert conn.status == 200

    assert %ExportLogsServiceResponse{partial_success: %{rejected_log_records: 1}} =
             ExportLogsServiceResponse.decode(conn.resp_body)

    conn = proto("/v1/traces", spans)
    assert conn.status == 200

    assert %ExportTraceServiceResponse{partial_success: %{rejected_spans: 1}} =
             ExportTraceServiceResponse.decode(conn.resp_body)

    kinds = p |> Incidents.for_patient() |> Enum.map(& &1.kind) |> Enum.sort()
    assert kinds == ["log", "telemetry"]
    assert Incidents.for_patient(p <> "-bad") == []
  end

  test "a negative enum value leaves out its span, not the export", %{patient: p} do
    # Span.kind = -1 (a ten-byte varint), in another app's resource of a
    # collector's export: the decoder refuses it, so the wire check leaves
    # that span out.
    bad_span = Span.encode(%Span{name: "x"}) <> <<6 * 8 + 0>> <> varint(Bitwise.bsl(1, 64) - 1)
    other = Resource.encode(resource(p <> "-bad"))

    spans =
      ld(1, ld(1, other) <> ld(2, ld(2, bad_span))) <> ExportTraceServiceRequest.encode(traces(p))

    assert_raise FunctionClauseError, fn -> ExportTraceServiceRequest.decode(spans) end

    conn = proto("/v1/traces", spans)
    assert conn.status == 200

    assert %ExportTraceServiceResponse{partial_success: %{rejected_spans: 1}} =
             ExportTraceServiceResponse.decode(conn.resp_body)

    assert [%{kind: "telemetry"}] = Incidents.for_patient(p)
  end

  test "deeply nested or huge JSON is refused before it is decoded" do
    deep = String.duplicate("[", 33) <> String.duplicate("]", 33)

    conn =
      post("/v1/logs", :zlib.gzip(~s({"resourceLogs": #{deep}})), [
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])

    assert conn.status == 413
    assert conn.resp_body =~ "nested deeper than 32"

    wide = "[" <> Enum.join(List.duplicate("0", 100_001), ",") <> "]"

    conn =
      post("/v1/traces", ~s({"resourceSpans": #{wide}}), [{"content-type", "application/json"}])

    assert conn.status == 413
    assert conn.resp_body =~ "more than 100000 values"

    # Brackets inside strings don't count, escapes are skipped.
    assert :ok = Limits.check_json(~s({"a": "[[[[\\"]]]]"}), 2, 10)
    assert {:error, _} = Limits.check_json("[[[", 2, 10)

    # Alertmanager uses the same bounds alert by alert: a deep alert is
    # left out on its own, never decoded.
    alert =
      conn(:post, "/ingest/alertmanager", ~s({"alerts": #{deep}}))
      |> Map.put(:host, "localhost")
      |> put_req_header("content-type", "application/json")

    assert %{status: 200, resp_body: body} = Router.call(alert, [])
    assert %{"accepted" => 0, "rejected" => 1} = Jason.decode!(body)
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
