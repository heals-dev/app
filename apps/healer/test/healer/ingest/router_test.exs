defmodule Healer.Ingest.RouterTest do
  use Healer.DataCase, async: false

  import Plug.Conn
  import Plug.Test, except: [conn: 2, conn: 3]

  alias Healer.Incidents
  alias Healer.Ingest.{Router, Throttle}

  alias Opentelemetry.Proto.Collector.Logs.V1.{
    ExportLogsServiceRequest,
    ExportLogsServiceResponse
  }

  alias Opentelemetry.Proto.Common.V1.{AnyValue, KeyValue}
  alias Opentelemetry.Proto.Logs.V1.{LogRecord, ResourceLogs, ScopeLogs}
  alias Opentelemetry.Proto.Resource.V1.Resource

  @moduletag :capture_log

  # Tokenless ingest answers only requests naming a loopback host.
  defp conn(method, path, body \\ nil),
    do: %{Plug.Test.conn(method, path, body) | host: "localhost"}

  setup do
    Throttle.reset()
    on_exit(&Throttle.reset/0)
  end

  defp alert(patient) do
    %{
      "status" => "firing",
      "labels" => %{
        "alertname" => "CheckoutDown",
        "heals_patient" => patient,
        "severity" => "critical"
      },
      "startsAt" => "2026-12-10T12:00:00Z",
      "fingerprint" => "f-#{patient}"
    }
  end

  defp post_json(path, body, headers \\ []) do
    conn =
      conn(:post, path, Jason.encode!(body)) |> put_req_header("content-type", "application/json")

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Router.call(Router.init([]))
  end

  defp with_token(token) do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    Application.put_env(:healer, :http_ingest, Keyword.put(cfg, :token, token))
    on_exit(fn -> Application.put_env(:healer, :http_ingest, cfg) end)
  end

  test "a sender has a bounded number of requests in decode at once", %{patient: p} do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    Application.put_env(:healer, :http_ingest, Keyword.put(cfg, :max_decodes_per_sender, 1))
    on_exit(fn -> Application.put_env(:healer, :http_ingest, cfg) end)
    body = %{"version" => "4", "alerts" => [alert(p)]}

    # Another request of the same sender, still being decoded.
    test = self()

    holder =
      spawn_link(fn ->
        Registry.register(Healer.DecodeRegistry, {:ingest, "ingest:loopback"}, 1)
        send(test, :holding)
        Process.sleep(:infinity)
      end)

    assert_receive :holding
    conn = post_json("/ingest/alertmanager", body)
    assert conn.status == 429
    assert Incidents.for_patient(p) == []

    # Once it is done, and after each request, the slot is free again.
    Process.unlink(holder)
    Process.exit(holder, :kill)

    eventually(fn ->
      Registry.lookup(Healer.DecodeRegistry, {:ingest, "ingest:loopback"}) == []
    end)

    assert post_json("/ingest/alertmanager", body).status == 200
    assert post_json("/ingest/alertmanager", body).status == 200
    assert Registry.lookup(Healer.DecodeRegistry, {:ingest, "ingest:loopback"}) == []
  end

  test "an Alertmanager webhook opens an incident; re-sends don't double count", %{patient: p} do
    body = %{"version" => "4", "alerts" => [alert(p), %{alert(p) | "status" => "resolved"}]}

    conn = post_json("/ingest/alertmanager", body)
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body) == %{"accepted" => 1, "rejected" => 0, "skipped" => 1}

    post_json("/ingest/alertmanager", body)

    assert [%{kind: "vital", source: "CheckoutDown", severity: "critical", signal_count: 1}] =
             Incidents.for_patient(p)
  end

  test "OTLP JSON logs and traces open incidents", %{patient: p} do
    res = %{"attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => p}}]}
    log = %{"severityNumber" => 17, "body" => %{"stringValue" => "boom"}}
    span = %{"name" => "GET /", "status" => %{"code" => 2}}

    conn =
      post_json("/v1/logs", %{
        "resourceLogs" => [%{"resource" => res, "scopeLogs" => [%{"logRecords" => [log]}]}]
      })

    assert Jason.decode!(conn.resp_body)["accepted"] == 1

    conn =
      post_json("/v1/traces", %{
        "resourceSpans" => [%{"resource" => res, "scopeSpans" => [%{"spans" => [span]}]}]
      })

    assert Jason.decode!(conn.resp_body)["accepted"] == 1

    assert Incidents.for_patient(p) |> Enum.map(& &1.kind) |> Enum.sort() == ["log", "telemetry"]
  end

  test "OTLP with another content type is refused with a hint" do
    conn =
      conn(:post, "/v1/logs", "x")
      |> put_req_header("content-type", "text/plain")
      |> Router.call([])

    assert conn.status == 415
    assert conn.resp_body =~ "application/x-protobuf"
  end

  test "with a token configured, ingest needs it; health checks don't", %{patient: p} do
    with_token("s3cret-0123456789abcdef0123456789abcdef")
    body = %{"alerts" => [alert(p)]}

    assert post_json("/ingest/alertmanager", body).status == 401

    assert post_json("/ingest/alertmanager", body, [{"authorization", "Bearer wrong"}]).status ==
             401

    assert post_json("/ingest/alertmanager", body, [
             {"authorization", "Bearer s3cret-0123456789abcdef0123456789abcdef"}
           ]).status ==
             200

    assert (conn(:get, "/healthz") |> Router.call([])).status == 200
  end

  test "/healthz never reads or decodes a body, without a token or a rate limit" do
    with_token("s3cret-0123456789abcdef0123456789abcdef")

    for method <- [:get, :post, :put] do
      # A body that would fail to decode: if it were parsed, this would be 400.
      conn =
        conn(method, "/healthz", "{not json")
        |> put_req_header("content-type", "application/json")
        |> Router.call(Router.init([]))

      assert conn.status == if(method == :get, do: 200, else: 404)
      assert %Plug.Conn.Unfetched{} = conn.body_params
    end
  end

  defp with_ingest(opts) do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    Application.put_env(:healer, :http_ingest, Keyword.merge(cfg, opts))
    on_exit(fn -> Application.put_env(:healer, :http_ingest, cfg) end)
  end

  defp bearer(t), do: [{"authorization", "Bearer " <> t}]

  test "a token reports only for its own patients; others count as rejected", %{patient: p} do
    other = p <> "-other"

    with_ingest(
      tokens: [
        %{token: "for-p-0123456789abcdef0123456789abcdef", patients: [p]},
        %{token: "for-other-0123456789abcdef0123456789abcdef", patients: [other]}
      ]
    )

    body = %{"alerts" => [alert(p), alert(other)]}

    conn =
      post_json("/ingest/alertmanager", body, bearer("for-p-0123456789abcdef0123456789abcdef"))

    assert %{"accepted" => 1, "rejected" => 1} = Jason.decode!(conn.resp_body)
    assert [_] = Incidents.for_patient(p)
    assert [] = Incidents.for_patient(other)

    assert post_json(
             "/ingest/alertmanager",
             body,
             bearer("nope-0123456789abcdef0123456789abcdef")
           ).status == 401
  end

  test "OTLP JSON only from a token for one patient; a shared sender exports protobuf",
       %{patient: p} do
    one = "one-0123456789abcdef0123456789abcdef"
    two = "two-0123456789abcdef0123456789abcdef"
    any = "any-0123456789abcdef0123456789abcdef"

    with_ingest(
      token: any,
      tokens: [
        %{id: "one", token: one, patients: [p]},
        %{id: "two", token: two, patients: [p, p <> "-other"]}
      ]
    )

    res = %{"attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => p}}]}
    log = %{"severityNumber" => 17, "body" => %{"stringValue" => "boom"}}
    body = %{"resourceLogs" => [%{"resource" => res, "scopeLogs" => [%{"logRecords" => [log]}]}]}

    for token <- [two, any] do
      conn = post_json("/v1/logs", body, bearer(token))
      assert conn.status == 415
      assert conn.resp_body =~ "protobuf"
    end

    assert [] = Incidents.for_patient(p)
    conn = post_json("/v1/logs", body, bearer(one))
    assert %{"accepted" => 1} = Jason.decode!(conn.resp_body)
  end

  test "ingest can't send probe-only kinds unless the token allows them", %{patient: p} do
    crash = put_in(alert(p), ["labels", "heals_kind"], "crash")
    gave_up = put_in(alert(p), ["labels", "heals_kind"], "supervisor_gave_up")
    gave_up = Map.put(gave_up, "fingerprint", "g-#{p}")

    with_ingest(
      tokens: [
        %{token: "plain-0123456789abcdef0123456789abcdef", patients: :any},
        %{token: "probe-0123456789abcdef0123456789abcdef", patients: [p], probe_kinds: true}
      ]
    )

    conn =
      post_json(
        "/ingest/alertmanager",
        %{"alerts" => [crash, gave_up]},
        bearer("plain-0123456789abcdef0123456789abcdef")
      )

    assert %{"accepted" => 0, "rejected" => 2} = Jason.decode!(conn.resp_body)
    assert [] = Incidents.for_patient(p)

    conn =
      post_json(
        "/ingest/alertmanager",
        %{"alerts" => [crash]},
        bearer("probe-0123456789abcdef0123456789abcdef")
      )

    assert %{"accepted" => 1} = Jason.decode!(conn.resp_body)
  end

  test "without a token, loopback ingest still refuses probe kinds by default", %{patient: p} do
    crash = put_in(alert(p), ["labels", "heals_kind"], "crash")
    conn = post_json("/ingest/alertmanager", %{"alerts" => [crash]})
    assert %{"accepted" => 0, "rejected" => 1} = Jason.decode!(conn.resp_body)

    with_ingest(allow_probe_kinds: true)
    conn = post_json("/ingest/alertmanager", %{"alerts" => [crash]})
    assert %{"accepted" => 1} = Jason.decode!(conn.resp_body)
  end

  test "an empty bearer never matches", %{patient: p} do
    with_ingest(tokens: [%{token: "t-0123456789abcdef0123456789abcdef", patients: :any}])

    conn =
      post_json("/ingest/alertmanager", %{"alerts" => [alert(p)]}, [{"authorization", "Bearer "}])

    assert conn.status == 401
  end

  test "a request carries at most max_signals signals; the rest are rejected", %{patient: p} do
    with_ingest(max_signals: 2)
    alerts = for i <- 1..5, do: Map.put(alert(p), "fingerprint", "f-#{i}")
    conn = post_json("/ingest/alertmanager", %{"alerts" => alerts})
    assert %{"accepted" => 2, "rejected" => 3} = Jason.decode!(conn.resp_body)
  end

  test "max_signals counts only allowed signals, shared between the request's patients", %{
    patient: p
  } do
    flood = p <> "-flood"
    many = for i <- 1..10, do: %{alert(flood) | "fingerprint" => "x-#{i}"}
    mine = for i <- 1..2, do: %{alert(p) | "fingerprint" => "m-#{i}"}
    t = String.duplicate("s", 40)

    # A token for p only: the other patient's records take no room.
    with_ingest(max_signals: 4, tokens: [%{token: t, patients: [p]}])
    conn = post_json("/ingest/alertmanager", %{"alerts" => many ++ mine}, bearer(t))
    assert %{"accepted" => 2, "rejected" => 10} = Jason.decode!(conn.resp_body)

    # A token for both: an even share each (OTLP protobuf, where a
    # request may hold several patients' records).
    Throttle.reset()
    with_ingest(max_signals: 4, tokens: [%{token: t, patients: :any}])
    two = p <> "-two"
    body = otlp_errors([{flood, 10}, {two, 2}])
    conn = post_proto("/v1/logs", body, bearer(t))
    assert conn.status == 200
    assert %{partial_success: %{rejected_log_records: 8}} = logs_response(conn)
    assert [_ | _] = Incidents.for_patient(two)
  end

  defp otlp_errors(counts) do
    resources =
      for {patient, n} <- counts do
        records =
          for i <- 1..n do
            %LogRecord{
              time_unix_nano: 1_797_000_000_000_000_000 + i,
              severity_number: :SEVERITY_NUMBER_ERROR,
              body: %AnyValue{value: {:string_value, "failed #{i}"}},
              attributes: [
                %KeyValue{
                  key: "exception.type",
                  value: %AnyValue{value: {:string_value, "E#{i}"}}
                }
              ]
            }
          end

        attr = %KeyValue{key: "service.name", value: %AnyValue{value: {:string_value, patient}}}

        %ResourceLogs{
          resource: %Resource{attributes: [attr]},
          scope_logs: [%ScopeLogs{log_records: records}]
        }
      end

    ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{resource_logs: resources})
  end

  defp post_proto(path, body, headers) do
    conn = conn(:post, path, body) |> put_req_header("content-type", "application/x-protobuf")

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Router.call(Router.init([]))
  end

  defp logs_response(conn),
    do: ExportLogsServiceResponse.decode(conn.resp_body)

  test "an Alertmanager notification from a token for several patients is split by patient",
       %{patient: p} do
    other = p <> "-other"
    stranger = p <> "-stranger"
    t = String.duplicate("g", 40)
    two = String.duplicate("h", 40)

    with_ingest(
      tokens: [
        %{id: "shared", token: t, patients: :any},
        %{id: "two", token: two, patients: [p, other]}
      ]
    )

    # Not grouped by heals_patient: each patient's alert counts.
    conn = post_json("/ingest/alertmanager", %{"alerts" => [alert(other), alert(p)]}, bearer(t))
    assert %{"accepted" => 2, "rejected" => 0} = Jason.decode!(conn.resp_body)
    assert [_] = Incidents.for_patient(p)
    assert [_] = Incidents.for_patient(other)

    # A patient the token may not report for: its alert refused and logged,
    # the others kept.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        mixed = %{"alerts" => [alert(stranger), %{alert(p) | "fingerprint" => "f2"}]}
        conn = post_json("/ingest/alertmanager", mixed, bearer(two))
        assert %{"accepted" => 1, "rejected" => 1} = Jason.decode!(conn.resp_body)
      end)

    assert log =~
             "ingest: Alertmanager from ingest:two: 1 alerts for patients this token may not report for refused"

    assert Incidents.for_patient(stranger) == []
  end

  test "one patient's alerts past a bound or of the wrong type leave the others' alerts in the notification",
       %{patient: p} do
    flood = p <> "-flood"
    t = String.duplicate("l", 40)
    with_ingest(tokens: [%{id: "lone", token: t, patients: :any}])
    deep = Map.put(alert(flood), "annotations", nest(40))
    wrong = Map.put(alert(flood), "startsAt", %{"not" => "a time"})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn =
          post_json("/ingest/alertmanager", %{"alerts" => [deep, wrong, alert(p)]}, bearer(t))

        assert %{"accepted" => 1, "rejected" => 2} = Jason.decode!(conn.resp_body)
      end)

    assert log =~
             "ingest: Alertmanager from ingest:lone: 2 alerts malformed or past a limit left out"

    assert [_] = Incidents.for_patient(p)
  end

  test "a patient's alerts past its fair share of a notification's values are left out, the others' kept",
       %{patient: p} do
    flood = p <> "-flood"
    t = String.duplicate("f", 40)
    with_ingest(tokens: [%{id: "shared", token: t, patients: :any}])
    # About 5000 values an alert: 30 of them hold three times the 50,000 a
    # notification's alerts share.
    big = Map.new(1..2_500, &{"k#{&1}", "v"})

    floods =
      for i <- 1..30,
          do: %{alert(flood) | "fingerprint" => "flood-#{i}"} |> Map.put("annotations", big)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = post_json("/ingest/alertmanager", %{"alerts" => floods ++ [alert(p)]}, bearer(t))
        assert conn.status == 200
        assert %{"accepted" => accepted, "rejected" => rejected} = Jason.decode!(conn.resp_body)
        assert accepted + rejected == 31 and rejected >= 15
      end)

    assert log =~
             ~r/ingest: Alertmanager from ingest:shared: \d+ alerts of 1 patients past their share/

    assert [_] = Incidents.for_patient(p)

    # A token that lists its patients: the line is the patient's own. One for
    # any patient (names the alerts choose): one line however many there are.
    listed = String.duplicate("e", 40)
    with_ingest(tokens: [%{id: "listed", token: listed, patients: [flood, p]}])
    floods = for f <- floods, do: %{f | "fingerprint" => f["fingerprint"] <> "-l"}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        post_json("/ingest/alertmanager", %{"alerts" => floods}, bearer(listed))
      end)

    assert log =~ ~r/from ingest:listed: \d+ alerts of patient "#{flood}" past its share/

    with_ingest(tokens: [%{id: "shared", token: t, patients: :any}])
    # 30 names with three large alerts each: past twice the notification's
    # values, most names have alerts left out.
    many =
      for i <- 1..30,
          j <- 1..3,
          do:
            %{alert("#{p}-n#{i}") | "fingerprint" => "n#{i}-#{j}"} |> Map.put("annotations", big)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = post_json("/ingest/alertmanager", %{"alerts" => many}, bearer(t))
        assert %{"rejected" => rejected} = Jason.decode!(conn.resp_body)
        assert rejected > 20
      end)

    lines = log |> String.split("\n") |> Enum.filter(&(&1 =~ "past"))
    assert length(lines) == 1, log
  end

  test "an Alertmanager notification that isn't a JSON object is refused and logged; alerts without a patient are skipped",
       %{patient: p} do
    t = String.duplicate("m", 40)
    with_ingest(tokens: [%{id: "many", token: t, patients: :any}])
    unlabelled = Map.update!(alert(p), "labels", &Map.delete(&1, "heals_patient"))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = post_json("/ingest/alertmanager", %{"alerts" => [unlabelled, alert(p)]}, bearer(t))
        assert %{"accepted" => 1, "skipped" => 1} = Jason.decode!(conn.resp_body)

        for body <- ["{not json", "[]", ~s({"alerts": [{}, }), ~s({"alerts": [1 2]})] do
          conn =
            conn(:post, "/ingest/alertmanager", body)
            |> put_req_header("content-type", "application/json")
            |> put_req_header("authorization", "Bearer " <> t)
            |> Router.call([])

          assert conn.status == 400, body
        end
      end)

    assert log =~ "ingest: Alertmanager from ingest:many: notification refused (400): malformed"
  end

  test "an Alertmanager body that isn't JSON is refused unread, and its connection closed" do
    conn =
      conn(:post, "/ingest/alertmanager", String.duplicate("x", 1_000))
      |> put_req_header("content-type", "text/plain")
      |> put_req_header("content-length", "1000")
      |> Router.call([])

    assert conn.status == 415
    assert get_resp_header(conn, "connection") == ["close"]
  end

  defp nest(0), do: "x"
  defp nest(n), do: %{"a" => nest(n - 1)}

  test "a sender for several patients has a bucket per patient below its own", %{patient: p} do
    flood = p <> "-flood"
    t = String.duplicate("s", 40)
    one = String.duplicate("o", 40)

    with_ingest(
      tokens: [%{token: t, patients: :any}, %{id: "one", token: one, patients: [flood]}],
      rate_limit: [
        signals_per_second: 0.001,
        signal_burst: 100,
        patient_signals_per_second: 0.001,
        patient_signal_burst: 3
      ]
    )

    batch = fn patient, n ->
      %{"alerts" => for(i <- 1..n, do: %{alert(patient) | "fingerprint" => "#{patient}-#{i}"})}
    end

    # One patient's flood takes its own share only...
    conn = post_json("/ingest/alertmanager", batch.(flood, 10), bearer(t))
    assert %{"accepted" => 3, "rejected" => 7} = Jason.decode!(conn.resp_body)
    conn = post_json("/ingest/alertmanager", batch.(flood, 10), bearer(t))
    assert conn.status == 429

    # ...and the others' signals in the next notification still count.
    conn = post_json("/ingest/alertmanager", batch.(p, 2), bearer(t))
    assert %{"accepted" => 2, "rejected" => 0} = Jason.decode!(conn.resp_body)

    # A token for one patient has no bucket below its own.
    conn = post_json("/ingest/alertmanager", batch.(flood, 10), bearer(one))
    assert %{"accepted" => 10} = Jason.decode!(conn.resp_body)
  end

  test "a patient name that can't be stored names no bucket", %{patient: p} do
    t = String.duplicate("n", 40)
    with_ingest(tokens: [%{token: t, patients: :any}])
    long = String.duplicate("x", 256)
    conn = post_proto("/v1/logs", otlp_errors([{long, 1}, {p, 1}]), bearer(t))
    assert %{partial_success: %{rejected_log_records: 1}} = logs_response(conn)

    keys = :ets.select(Throttle.Buckets, [{{:"$1", :_, :_, :_, :_}, [], [:"$1"]}])
    assert Enum.any?(keys, &match?({:signals, _, ^p}, &1))
    refute Enum.any?(keys, &match?({:signals, _, ^long}, &1))
    assert [_] = Incidents.for_patient(p)
  end

  test "malformed JSON is a 400 without details; unknown paths are 404" do
    conn =
      conn(:post, "/ingest/alertmanager", "{not json")
      |> put_req_header("content-type", "application/json")

    assert {400, _, "malformed export: a field of the wrong type"} =
             sent_resp(Router.call(conn, []))

    assert (conn(:get, "/nope") |> Router.call([])).status == 404

    conn =
      conn(:post, "/ingest/alertmanager", "x") |> put_req_header("content-type", "text/plain")

    assert Router.call(conn, []).status == 415
  end

  test "fields of the wrong type are a 400, not a crash", %{patient: p} do
    res = fn items_key, scopes_key, item ->
      %{
        "resource" => %{
          "attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => p}}]
        },
        scopes_key => [%{items_key => [item]}]
      }
    end

    bad_logs = [
      "not a record",
      %{"severityNumber" => 17, "body" => %{"stringValue" => 5}},
      %{
        "severityNumber" => 17,
        "attributes" => [%{"key" => "x", "value" => %{"intValue" => %{}}}]
      }
    ]

    for item <- bad_logs do
      body = %{"resourceLogs" => [res.("logRecords", "scopeLogs", item)]}
      assert %{status: 400} = post_json("/v1/logs", body)
    end

    span = %{"status" => %{"code" => 2}, "events" => "nope"}
    body = %{"resourceSpans" => [res.("spans", "scopeSpans", span)]}
    assert %{status: 400} = post_json("/v1/traces", body)

    # An alert of the wrong type is left out on its own.
    alert = Map.put(alert(p), "startsAt", %{"x" => 1})
    conn = post_json("/ingest/alertmanager", %{"alerts" => [alert]})
    assert %{status: 200} = conn
    assert %{"accepted" => 0, "rejected" => 1} = Jason.decode!(conn.resp_body)
    assert Incidents.for_patient(p) == []
  end

  test "a signal triage can't take is reported as rejected, and the rest still count", %{
    patient: p
  } do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :record_timeout_ms, 50))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :vital, source: "CheckoutDown"}))

    [{pid, _}] =
      Registry.lookup(
        Healer.IncidentRegistry,
        {p, HealCore.Signal.fingerprint(signal(p, %{kind: :vital, source: "CheckoutDown"}))}
      )

    :sys.suspend(pid)

    other = put_in(alert(p), ["labels", "alertname"], "OtherAlert")
    conn = post_json("/ingest/alertmanager", %{"alerts" => [alert(p), other]})
    :sys.resume(pid)

    assert Jason.decode!(conn.resp_body) == %{"accepted" => 1, "rejected" => 1, "skipped" => 0}
  end

  test "tokenless ingest refuses a request naming another host (DNS rebinding)", %{patient: p} do
    conn =
      %{
        Plug.Test.conn(:post, "/ingest/alertmanager", Jason.encode!(%{"alerts" => [alert(p)]}))
        | host: "evil.example"
      }
      |> put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))

    assert conn.status == 403
    assert Incidents.for_patient(p) == []

    for host <- ["localhost", "127.0.0.1", "127.8.8.8", "::1", "[::1]"],
        do: assert(Router.loopback_host?(host), host)

    for host <- ["evil.example", "localhost.evil", "10.0.0.1", "", nil],
        do: refute(Router.loopback_host?(host), inspect(host))
  end

  test "without a token and without the opt-in, ingest refuses every request", %{patient: p} do
    with_ingest(insecure_loopback: false)
    assert post_json("/ingest/alertmanager", %{"alerts" => [alert(p)]}).status == 401
  end

  test "repeated wrong tokens from one address get 429, others are unaffected", %{patient: p} do
    with_token("right#{String.duplicate("x", 32)}")
    body = %{"alerts" => [alert(p)]}

    for _ <- 1..10,
        do: assert(post_json("/ingest/alertmanager", body, bearer("wrong")).status == 401)

    assert post_json("/ingest/alertmanager", body, bearer("wrong")).status == 429
    # A sender with the right token on the same address is not locked out.
    assert post_json("/ingest/alertmanager", body, bearer("right#{String.duplicate("x", 32)}")).status ==
             200

    # Wrong tokens from that address still get 429.
    assert post_json("/ingest/alertmanager", body, bearer("wrong")).status == 429

    other =
      %{conn(:post, "/ingest/alertmanager", Jason.encode!(body)) | remote_ip: {127, 0, 0, 2}}
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer right#{String.duplicate("x", 32)}")
      |> Router.call(Router.init([]))

    assert other.status == 200
  end

  describe "rates per sender" do
    setup %{patient: p} do
      ingest = Application.fetch_env!(:healer, :http_ingest)
      on_exit(fn -> Application.put_env(:healer, :http_ingest, ingest) end)
      a = String.duplicate("a", 40)
      b = String.duplicate("b", 40)

      Application.put_env(
        :healer,
        :http_ingest,
        ingest
        |> Keyword.put(:tokens, [%{token: a, patients: :any}, %{token: b, patients: :any}])
        |> Keyword.put(:rate_limit,
          requests_per_second: 0.001,
          request_burst: 3,
          signals_per_second: 0.001,
          signal_burst: 4
        )
      )

      alerts = fn n ->
        %{
          "alerts" =>
            for(i <- 1..n, do: %{alert(p) | "fingerprint" => "r#{System.unique_integer()}-#{i}"})
        }
      end

      %{a: a, b: b, alerts: alerts}
    end

    test "signals over a sender's rate are rejected; all over it is 429", c do
      first = post_json("/ingest/alertmanager", c.alerts.(3), bearer(c.a))
      assert first.status == 200
      assert %{"accepted" => 3, "rejected" => 0} = Jason.decode!(first.resp_body)

      # One left in the bucket: one accepted, two rejected, still 200.
      second = post_json("/ingest/alertmanager", c.alerts.(3), bearer(c.a))
      assert second.status == 200
      assert %{"accepted" => 1, "rejected" => 2} = Jason.decode!(second.resp_body)

      # Empty: every signal over the rate.
      third = post_json("/ingest/alertmanager", c.alerts.(2), bearer(c.a))
      assert third.status == 429
      assert get_resp_header(third, "retry-after") == ["1"]
      assert %{"accepted" => 0, "rejected" => 2} = Jason.decode!(third.resp_body)

      # Another sender has its own bucket.
      other = post_json("/ingest/alertmanager", c.alerts.(2), bearer(c.b))
      assert other.status == 200
    end

    test "requests over a sender's rate get 429 before anything is read", c do
      for _ <- 1..3,
          do:
            assert(
              post_json("/ingest/alertmanager", c.alerts.(1), bearer(c.b)).status in [200, 429]
            )

      conn = post_json("/ingest/alertmanager", c.alerts.(1), bearer(c.b))
      assert conn.status == 429
      assert conn.resp_body == "too many requests"
    end
  end
end
