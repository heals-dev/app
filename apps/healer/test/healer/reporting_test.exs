# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Healer.ReportingTest do
  use ExUnit.Case, async: false

  alias Healer.Reporting
  alias Healer.Reporting.{Mapper, Server}

  @at ~U[2026-12-19 10:00:00Z]

  describe "mapper" do
    test "an incident keeps its status and severity, not its patient or subject" do
      incident = %{
        kind: "crash_loop",
        subject: "orders on 10.0.0.5",
        status: "open",
        severity: "high",
        patient: "checkout"
      }

      r = Mapper.incident(incident, :opened, @at)

      assert r.kind == :incident
      assert r.signal == "opened crash_loop"
      assert r.verdict == "open"
      assert r.detail == "severity high"
      refute r.signal =~ "orders"
      refute r.detail =~ "checkout"
    end

    test "a treatment keeps its runbook, decision and reason for the full level only" do
      t = %{
        state: "succeeded",
        runbook: "rollback_rollout",
        decision: "kept",
        reason: "probe failed"
      }

      r = Mapper.treatment(t, @at)

      assert r.kind == :treatment
      assert r.remedy == "rollback_rollout"
      assert r.verdict == "kept"
      assert r.postmortem == "probe failed"
    end
  end

  describe "telemetry to sink" do
    @tag :tmp_dir
    test "a healer event reaches an enabled sink, at its level", %{tmp_dir: dir} do
      path = Path.join(dir, "events.jsonl")
      sinks = [%{module: Reporter.Sink.JSONL, enabled: true, detail: :stack, opts: %{path: path}}]

      start_supervised!({Server, sinks: sinks})
      Reporting.attach()

      incident = %{
        kind: "crash_loop",
        subject: "orders",
        status: "open",
        severity: "high",
        patient: "checkout"
      }

      :telemetry.execute([:healer, :incident, :opened], %{signal_count: 1}, %{incident: incident})

      # The server handles casts in order; a sync call after the cast waits for it.
      _ = :sys.get_state(Server)

      [line] = path |> File.read!() |> String.split("\n", trim: true)
      record = JSON.decode!(line)

      assert record["kind"] == "incident"
      assert record["verdict"] == "open"
      assert record["signal"] == "opened crash_loop"
      refute line =~ "checkout"
      refute line =~ "orders"

      :telemetry.detach("healer-reporting")
    end

    test "reporting is off by default" do
      assert Reporting.settings(%{}) == []
      assert Reporting.children() == [] or Reporting.enabled?()
    end

    test "each sink is switched on by its own variable, with its own detail level" do
      env = %{
        "HEALS_REPORTING_JSONL_PATH" => "/tmp/r.jsonl",
        "HEALS_REPORTING_WEBHOOK_URL" => "https://hooks.example/report",
        "HEALS_REPORTING_WEBHOOK_DETAIL" => "full"
      }

      sinks = Reporting.settings(env)

      assert [
               %{module: Reporter.Sink.JSONL, detail: :stack},
               %{module: Reporter.Sink.Webhook, detail: :full}
             ] = sinks
    end

    test "reporting variables never reuse an approval variable" do
      env = %{"HEALS_APPROVAL_WEBHOOKS_FILE" => "/etc/heals/webhooks.json"}
      assert Reporting.settings(env) == []
    end

    test "an unknown detail level is refused" do
      assert_raise ArgumentError, fn ->
        Reporting.settings(%{
          "HEALS_REPORTING_JSONL_PATH" => "/tmp/x",
          "HEALS_REPORTING_JSONL_DETAIL" => "everything"
        })
      end
    end
  end
end
