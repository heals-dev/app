defmodule Healer.Ingest.ParsersTest do
  use ExUnit.Case, async: true

  alias Healer.Ingest.{Alertmanager, OTLP}

  @firing %{
    "status" => "firing",
    "labels" => %{
      "alertname" => "CheckoutLatencyHigh",
      "severity" => "critical",
      "heals_patient" => "checkout",
      "heals_subject" => "p99",
      "instance" => "10.0.0.7:8080"
    },
    "annotations" => %{"summary" => "p99 over 300 ms for 5 minutes"},
    "startsAt" => "2026-12-10T12:00:00.000Z",
    "endsAt" => "0001-01-01T00:00:00Z",
    "fingerprint" => "a1b2c3d4e5f60718"
  }

  defp alerts(list), do: %{"version" => "4", "status" => "firing", "alerts" => list}

  describe "Alertmanager" do
    test "a firing, labelled alert becomes a signal" do
      assert {[s], 0} = Alertmanager.to_signals(alerts([@firing]))

      assert s.patient == "checkout"
      assert s.kind == :vital
      assert s.source == "CheckoutLatencyHigh"
      assert s.subject == "p99"
      assert s.severity == :critical
      assert s.at == ~U[2026-12-10 12:00:00.000Z]
      assert s.id == "am-a1b2c3d4e5f60718-2026-12-10T12:00:00.000Z"

      assert s.data["labels"] == %{
               "alertname" => "CheckoutLatencyHigh",
               "severity" => "critical",
               "instance" => "10.0.0.7:8080"
             }

      assert s.data["annotations"]["summary"] =~ "p99"
    end

    test "re-sends of the same firing alert get the same id" do
      {[a], _} = Alertmanager.to_signals(alerts([@firing]))
      {[b], _} = Alertmanager.to_signals(alerts([@firing]))
      assert a.id == b.id
    end

    test "resolved, unlabelled and malformed alerts are skipped and counted" do
      resolved = %{@firing | "status" => "resolved"}
      unlabelled = %{@firing | "labels" => Map.delete(@firing["labels"], "heals_patient")}
      bad_kind = put_in(@firing, ["labels", "heals_kind"], "weather")
      bad_time = %{@firing | "startsAt" => "yesterday"}

      assert {[], 4} = Alertmanager.to_signals(alerts([resolved, unlabelled, bad_kind, bad_time]))
      assert {[], 0} = Alertmanager.to_signals(%{"nope" => true})
    end

    test "kind, severity and missing fields have sensible defaults" do
      a = %{
        "status" => "firing",
        "labels" => %{"heals_patient" => "p", "heals_kind" => "security", "severity" => "page"}
      }

      {[s], 0} = Alertmanager.to_signals(alerts([a]))
      assert {s.kind, s.severity, s.source, s.subject} == {:security, :critical, "unnamed", nil}
      assert s.id =~ "am-"

      for {label, sev} <- [
            {"error", :error},
            {"info", :info},
            {"warning", :warning},
            {nil, :warning}
          ] do
        {[s], 0} = Alertmanager.to_signals(alerts([put_in(a, ["labels", "severity"], label)]))
        assert s.severity == sev
      end
    end

    test "long values are cut and non-string values dropped" do
      a =
        @firing
        |> put_in(["annotations", "description"], String.duplicate("x", 500))
        |> put_in(["annotations", "n"], 1)

      {[s], 0} = Alertmanager.to_signals(alerts([a]))
      assert String.length(s.data["annotations"]["description"]) == 200
      refute Map.has_key?(s.data["annotations"], "n")
    end

    test "values are cut by bytes, not graphemes" do
      # One grapheme of 200 KB: a base character and combining marks.
      a =
        put_in(
          @firing,
          ["annotations", "description"],
          "a" <> String.duplicate("\u0301", 100_000)
        )

      {[s], 0} = Alertmanager.to_signals(alerts([a]))
      assert byte_size(s.data["annotations"]["description"]) <= 200
      assert String.valid?(s.data["annotations"]["description"])
    end
  end

  defp resource(attrs),
    do: %{
      "attributes" =>
        Enum.map(attrs, fn {k, v} -> %{"key" => k, "value" => %{"stringValue" => v}} end)
    }

  describe "OTLP logs" do
    defp logs(resource, records),
      do: %{
        "resourceLogs" => [%{"resource" => resource, "scopeLogs" => [%{"logRecords" => records}]}]
      }

    @error %{
      "timeUnixNano" => "1765368000000000000",
      "severityNumber" => 17,
      "severityText" => "ERROR",
      "body" => %{"stringValue" => "payment provider timed out"},
      "attributes" => [
        %{"key" => "exception.type", "value" => %{"stringValue" => "TimeoutError"}},
        %{"key" => "exception.message", "value" => %{"stringValue" => "read timeout"}},
        %{"key" => "http.status_code", "value" => %{"intValue" => "504"}}
      ],
      "traceId" => "5b8efff798038103d269b633813fc60c"
    }

    test "error records become :log signals grouped by exception type" do
      {[s], 0} =
        OTLP.logs(
          logs(resource([{"service.name", "payments"}, {"heals.patient", "shop"}]), [@error])
        )

      assert s.patient == "shop"
      assert s.kind == :log
      assert s.source == "payments"
      assert s.subject == "TimeoutError"
      assert s.severity == :error
      assert s.at == ~U[2025-12-10 12:00:00.000000Z]
      assert s.data["body"] == "payment provider timed out"
      assert s.data["exception_message"] == "read timeout"
      refute Map.has_key?(s.data, "http.status_code")
    end

    test "bodies and messages are cut by bytes, not graphemes" do
      big = "a" <> String.duplicate("\u0301", 100_000)
      record = put_in(@error, ["body", "stringValue"], big)
      {[s], 0} = OTLP.logs(logs(resource([{"service.name", "payments"}]), [record]))
      assert byte_size(s.data["body"]) <= 200
      assert String.valid?(s.data["body"])
    end

    test "a generic exception type is told apart by its message's shape" do
      generic = fn msg ->
        Map.put(@error, "attributes", [
          %{"key" => "exception.type", "value" => %{"stringValue" => "*errors.errorString"}},
          %{"key" => "exception.message", "value" => %{"stringValue" => msg}}
        ])
      end

      {[a, b, c], 0} =
        OTLP.logs(
          logs(resource([{"service.name", "checkout"}]), [
            generic.("stock lookup for sku 1234 timed out"),
            generic.("stock lookup for sku 98 timed out"),
            generic.("card declined")
          ])
        )

      assert a.subject == "*errors.errorString: stock lookup for sku <n> timed out"
      assert a.subject == b.subject
      assert c.subject == "*errors.errorString: card declined"
      refute HealCore.Signal.fingerprint(a) == HealCore.Signal.fingerprint(c)
    end

    test "info and warnings are skipped; FATAL is critical; service.name is the fallback patient" do
      info = %{@error | "severityNumber" => 9}
      fatal = Map.merge(@error, %{"severityNumber" => 21, "attributes" => []})
      {[s], 1} = OTLP.logs(logs(resource([{"service.name", "payments"}]), [info, fatal]))

      assert s.patient == "payments"
      assert s.severity == :critical
      assert s.subject == nil
    end

    test "records without a service or patient are skipped; odd times fall back to now" do
      assert {[], 1} = OTLP.logs(logs(%{}, [@error]))
      assert {[], 0} = OTLP.logs(%{"other" => 1})

      {[s], 0} =
        OTLP.logs(
          logs(resource([{"service.name", "p"}]), [
            Map.drop(@error, ["timeUnixNano"]) |> Map.put("observedTimeUnixNano", "garbage")
          ])
        )

      assert DateTime.diff(DateTime.utc_now(), s.at) < 5
    end

    test "time strings longer than a u64 (20 digits) are not parsed; out-of-range times are now" do
      at = fn time ->
        {[s], 0} =
          OTLP.logs(logs(resource([{"service.name", "p"}]), [%{@error | "timeUnixNano" => time}]))

        s.at
      end

      # 21 characters that would parse to a valid time: refused by length.
      assert DateTime.diff(DateTime.utc_now(), at.("001765368000000000000")) < 5

      assert DateTime.diff(
               DateTime.utc_now(),
               at.(String.duplicate("0", 12) <> "1765368000000000000")
             ) < 5

      # A huge digit string is refused without being turned into a bignum.
      assert DateTime.diff(DateTime.utc_now(), at.(String.duplicate("9", 200_000))) < 5
      # A number literal beyond u64 (Limits allows up to 64 digits) is now, not a crash.
      assert DateTime.diff(DateTime.utc_now(), at.(String.to_integer(String.duplicate("9", 60)))) <
               5

      # 20 digits is still fine.
      assert at.("01765368000000000000") == ~U[2025-12-10 12:00:00.000000Z]
    end

    test "each resource keeps its own identity; its attributes are converted once, not per record" do
      two = %{
        "resourceLogs" => [
          %{
            "resource" => resource([{"service.name", "a"}]),
            "scopeLogs" => [%{"logRecords" => [@error, @error]}]
          },
          %{"resource" => resource([{"service.name", "b"}]), "scopeLogs" => "not a list"},
          %{
            "resource" => resource([{"service.name", "c"}]),
            "scopeLogs" => [%{"logRecords" => [@error]}]
          }
        ]
      }

      {signals, 0} = OTLP.logs(two)
      assert Enum.map(signals, & &1.patient) == ["a", "a", "c"]

      # 4000 resource attributes x 2000 records: converted per record this is
      # 8 million conversions; converted once it takes milliseconds.
      big = resource([{"service.name", "big"} | Enum.map(1..4000, &{"attr.#{&1}", "v"})])
      records = List.duplicate(%{@error | "attributes" => []}, 2000)
      {micros, {out, 0}} = :timer.tc(fn -> OTLP.logs(logs(big, records)) end)
      assert length(out) == 2000
      assert micros < 1_000_000
    end

    test "a long service.name is cut once per resource, not passed to every record" do
      # One 3.5 MB service.name shared by 500 records: uncut, Triage would
      # segment the whole string once per record.
      long = String.duplicate("é", 1_750_000)
      records = List.duplicate(@error, 500)

      {out, 0} =
        OTLP.logs(logs(resource([{"service.name", long}, {"heals.patient", "shop"}]), records))

      assert length(out) == 500
      assert Enum.all?(out, &(&1.source == String.duplicate("é", 127)))
      assert Enum.all?(out, &(&1.patient == "shop"))
    end
  end

  describe "OTLP traces" do
    defp traces(resource, spans),
      do: %{"resourceSpans" => [%{"resource" => resource, "scopeSpans" => [%{"spans" => spans}]}]}

    @span %{
      "name" => "POST /charge",
      "traceId" => "5b8efff798038103d269b633813fc60c",
      "startTimeUnixNano" => 1_765_368_000_000_000_000,
      "endTimeUnixNano" => 1_765_368_001_000_000_000,
      "status" => %{"code" => 2, "message" => "upstream 504"},
      "events" => [
        %{
          "name" => "exception",
          "attributes" => [
            %{"key" => "exception.type", "value" => %{"stringValue" => "TimeoutError"}}
          ]
        }
      ]
    }

    test "error spans become :telemetry signals, subject by exception type" do
      ok = %{@span | "status" => %{"code" => 1}}
      {[s], 1} = OTLP.traces(traces(resource([{"service.name", "payments"}]), [@span, ok]))

      assert {s.kind, s.source, s.subject, s.severity} ==
               {:telemetry, "payments", "TimeoutError", :error}

      assert s.data["status_message"] == "upstream 504"
      assert s.at == ~U[2025-12-10 12:00:01.000000Z]
    end

    test "without an exception event the span name is the subject" do
      {[s], 0} =
        OTLP.traces(
          traces(resource([{"service.name", "payments"}]), [Map.delete(@span, "events")])
        )

      assert s.subject == "POST /charge"
      assert {[], 0} = OTLP.traces(%{})
    end
  end

  describe "odd inputs" do
    test "every OTLP attribute type is read; unknown ones and junk entries are ignored" do
      attrs = [
        %{"key" => "exception.type", "value" => %{"boolValue" => true}},
        %{"key" => "event.name", "value" => %{"doubleValue" => 1.5}},
        %{"key" => "skip", "value" => %{"arrayValue" => %{"values" => []}}},
        "not an attribute"
      ]

      res = %{"attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => "svc"}}]}

      body = %{
        "resourceLogs" => [
          %{
            "resource" => res,
            "scopeLogs" => [%{"logRecords" => [%{"severityNumber" => 18, "attributes" => attrs}]}]
          }
        ]
      }

      {[s], 0} = OTLP.logs(body)
      assert s.subject == "true"
      assert s.data["body"] == nil
    end

    test "Alertmanager: an empty subject label means no subject; non-map annotations are ignored" do
      a = %{
        "status" => "firing",
        "labels" => %{"heals_patient" => "p", "heals_subject" => ""},
        "annotations" => "oops"
      }

      {[s], 0} = Alertmanager.to_signals(%{"alerts" => [a]})
      assert s.subject == nil
      assert s.data["annotations"] == %{}
    end
  end
end
