defmodule Healer.Healing.SmokeTest do
  @moduledoc """
  `heals doctor --smoke` end to end over real gRPC: the healer's own smoke
  signal, an incident, the built-in heals/smoke runbook, a signed no-op step
  run by a real probe, the settle window, kept.
  """
  use Healer.DataCase, async: false

  alias Healer.Healing.{IntentLog, Signer, Smoke}
  alias Healer.Release

  @moduletag :capture_log
  @port 17_453

  setup do
    start_supervised!(
      {GRPC.Server.Supervisor,
       servers: [Healer.ProbeLink.Server],
       port: @port,
       start_server: true,
       adapter_opts: [ip: {127, 0, 0, 1}]}
    )

    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing,
        enabled: true,
        settle_ms: 300,
        grace_ms: 0,
        step_timeout_ms: 3_000,
        smoke_interval_ms: 0
      )
    )

    on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
    :ok
  end

  defp connect(p, remedies) do
    key_file = Application.fetch_env!(:healer, :signing)[:key_file]

    start_supervised!(
      {HealProbe,
       patient: p,
       healer: "127.0.0.1:#{@port}",
       insecure_loopback: true,
       healer_keys: [Signer.public_file(key_file)],
       remedies: remedies,
       flush_ms: 20}
    )

    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end, 5_000)
  end

  defp smoke(p, opts \\ []),
    do: Release.smoke_heal(p, fn _ -> :ok end, [timeout_ms: 10_000, poll_ms: 20] ++ opts)

  test "a real heal that changes nothing: applied, verified, kept, each stage timed", %{
    patient: p
  } do
    connect(p, [HealProbe.Remedy.SmokeNoop])

    assert %{
             "ok" => true,
             "state" => "kept",
             "patient" => ^p,
             "stages" => stages,
             "treatment" => t
           } =
             smoke(p)

    names = Enum.map(stages, & &1["stage"])
    assert hd(names) == "signal"
    assert "applied" in names and "verifying" in names and List.last(names) == "kept"
    assert Enum.all?(stages, &(is_integer(&1["ms"]) and &1["ms"] >= 0))

    # Started and finished in the intent log, as smoke.
    log = Repo.all(Healer.Healing.IntentEntry) |> Enum.map(&{&1.event, &1.data})

    assert {"smoke_started", %{"patient" => ^p, "by" => "heals doctor"}} =
             List.keyfind(log, "smoke_started", 0)

    assert {"smoke_finished", %{"state" => "kept", "treatment" => ^t}} =
             List.keyfind(log, "smoke_finished", 0)

    assert :ok = IntentLog.verify()

    # The incident says what it was.
    [incident] = Healer.Incidents.for_patient(p)
    assert incident.source == "heals/smoke"
  end

  test "once per smoke_interval_ms", %{patient: p} do
    connect(p, [HealProbe.Remedy.SmokeNoop])
    assert %{"ok" => true} = smoke(p)

    healing = Application.fetch_env!(:healer, :healing)
    Application.put_env(:healer, :healing, Keyword.put(healing, :smoke_interval_ms, 600_000))
    assert %{"ok" => false, "error" => "a smoke heal of " <> _} = smoke(p)
  end

  test "a probe that doesn't offer smoke_noop, and no probe, are refused before any signal", %{
    patient: p
  } do
    assert %{"ok" => false, "error" => "no probe of " <> _} = smoke(p)
    connect(p, [])
    assert %{"ok" => false, "error" => error} = smoke(p)
    assert error =~ "doesn't offer smoke_noop"
    assert Healer.Incidents.for_patient(p) == []
  end

  test "no treatment within the deadline is reported", %{patient: p} do
    connect(p, [HealProbe.Remedy.SmokeNoop])
    healing = Application.fetch_env!(:healer, :healing)
    Application.put_env(:healer, :healing, Keyword.put(healing, :enabled, false))

    assert %{"ok" => false, "error" => "no treatment was proposed", "stages" => []} =
             smoke(p, timeout_ms: 300)
  end

  test "only the healer's smoke principal may send the smoke source", %{patient: p} do
    signal = signal(p, %{kind: :telemetry, source: Smoke.source()})

    for principal <- [nil, "patient:" <> p, "probe:k8s", "ingest:abc", "loopback:" <> p] do
      assert {:error, {:invalid_signal, :reserved_source}} =
               Healer.Triage.ingest(signal, principal)
    end

    assert {:ok, _} = Healer.Triage.ingest(signal, Smoke.sender())
  end
end
