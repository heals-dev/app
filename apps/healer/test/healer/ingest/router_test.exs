defmodule Healer.Ingest.RouterTest do
  use Healer.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Healer.Incidents
  alias Healer.Ingest.Router

  @moduletag :capture_log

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
    with_token("s3cret")
    body = %{"alerts" => [alert(p)]}

    assert post_json("/ingest/alertmanager", body).status == 401

    assert post_json("/ingest/alertmanager", body, [{"authorization", "Bearer wrong"}]).status ==
             401

    assert post_json("/ingest/alertmanager", body, [{"authorization", "Bearer s3cret"}]).status ==
             200

    assert (conn(:get, "/healthz") |> Router.call([])).status == 200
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
      tokens: [%{token: "for-p", patients: [p]}, %{token: "for-other", patients: [other]}]
    )

    body = %{"alerts" => [alert(p), alert(other)]}

    conn = post_json("/ingest/alertmanager", body, bearer("for-p"))
    assert %{"accepted" => 1, "rejected" => 1} = Jason.decode!(conn.resp_body)
    assert [_] = Incidents.for_patient(p)
    assert [] = Incidents.for_patient(other)

    assert post_json("/ingest/alertmanager", body, bearer("nope")).status == 401
  end

  test "ingest can't send probe-only kinds unless the token allows them", %{patient: p} do
    crash = put_in(alert(p), ["labels", "heals_kind"], "crash")
    gave_up = put_in(alert(p), ["labels", "heals_kind"], "supervisor_gave_up")
    gave_up = Map.put(gave_up, "fingerprint", "g-#{p}")

    with_ingest(
      tokens: [
        %{token: "plain", patients: :any},
        %{token: "probe", patients: [p], probe_kinds: true}
      ]
    )

    conn = post_json("/ingest/alertmanager", %{"alerts" => [crash, gave_up]}, bearer("plain"))
    assert %{"accepted" => 0, "rejected" => 2} = Jason.decode!(conn.resp_body)
    assert [] = Incidents.for_patient(p)

    conn = post_json("/ingest/alertmanager", %{"alerts" => [crash]}, bearer("probe"))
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
    with_ingest(tokens: [%{token: "t", patients: :any}])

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

  test "malformed JSON is a 400 without details; unknown paths are 404" do
    conn =
      conn(:post, "/ingest/alertmanager", "{not json")
      |> put_req_header("content-type", "application/json")

    assert {400, _, "bad request"} = sent_resp(catch_error_conn(conn))

    assert (conn(:get, "/nope") |> Router.call([])).status == 404

    conn =
      conn(:post, "/ingest/alertmanager", "x") |> put_req_header("content-type", "text/plain")

    assert Router.call(conn, []).status == 415
  end

  # Plug.ErrorHandler sends the response, then re-raises for the server to log.
  defp catch_error_conn(conn) do
    Router.call(conn, [])
  rescue
    _ -> conn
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
end
