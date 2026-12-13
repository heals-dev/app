defmodule Healer.Healing.SmokeTest do
  @moduledoc """
  `heals doctor --smoke` end to end over real gRPC: the healer's own smoke
  signal, an incident, the built-in heals/smoke runbook, a signed no-op step
  run by a real probe, the settle window, kept.
  """
  use Healer.DataCase, async: false

  alias Healer.Healing.{IntentLog, Runbooks, Signer, Smoke}
  alias Healer.Incidents.Incident
  alias Healer.ProbeLink.{Session, TLS}
  alias Healer.Release
  alias Healer.TestPKI
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log
  @port 17_453
  @tls_port 17_454

  setup context do
    # A test tagged :tls starts its own (mTLS) listener: one per server.
    unless context[:tls] do
      start_supervised!(
        {GRPC.Server.Supervisor,
         servers: [Healer.ProbeLink.Server],
         port: @port,
         start_server: true,
         adapter_opts: [ip: {127, 0, 0, 1}]}
      )
    end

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

  # heal-k8s as it links: a multi-patient probe (spiffe://heals.dev/probe/k8s)
  # serving `p`, over mTLS, offering smoke_noop.
  defp connect_k8s(p) do
    dir = Path.join(System.tmp_dir!(), "heals-pki-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    pki = TestPKI.ca(dir)
    allow_k8s([p])

    tls = Keyword.take(pki.server, [:certfile, :keyfile, :cacertfile])
    {:ok, adapter_opts} = TLS.adapter_opts(ip: {127, 0, 0, 1}, tls: tls)
    start_supervised!(Healer.Application.probe_link_server(@tls_port, adapter_opts))

    client = TestPKI.client(pki, "k8s", "spiffe://heals.dev/probe/k8s")
    key_file = Application.fetch_env!(:healer, :signing)[:key_file]

    start_supervised!(
      {HealProbe,
       patient: p,
       healer: "localhost:#{@tls_port}",
       tls: Keyword.take(client, [:certfile, :keyfile, :cacertfile]),
       healer_keys: [Signer.public_file(key_file)],
       remedies: [HealProbe.Remedy.SmokeNoop],
       flush_ms: 20}
    )

    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end, 5_000)
  end

  defp allow_k8s(patients) do
    link = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{"k8s" => patients})
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)
  end

  # A session without a stream, by `identity`'s certificate, offering smoke_noop.
  defp fake_session(p, identity) do
    {:ok, d} = HealCore.Remedy.descriptor(HealProbe.Remedy.SmokeNoop)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: p,
      probe_kind: "fake",
      protocol_version: HealProtocol.version(),
      remedies: [Convert.descriptor_to_wire(d)]
    }

    {:cont, [%{body: {:welcome, w}}], _s} =
      Session.handle(%V1.ProbeMessage{body: {:hello, hello}}, Session.new(nil, identity))

    w.session_id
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
    assert error =~ "offers smoke_noop"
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

  @tag :tls
  test "heal-k8s alone, a multi-patient probe offering smoke_noop, runs the smoke heal: kept",
       %{patient: p} do
    connect_k8s(p)
    assert Smoke.executor(p) == "probe:k8s"

    assert %{"ok" => true, "state" => "kept", "treatment" => id} = smoke(p)
    t = Repo.get!(Healer.Healing.Treatment, id)
    assert t.executor == "probe:k8s"
    assert t.senders == [Smoke.sender()]

    log = Repo.all(Healer.Healing.IntentEntry) |> Enum.map(& &1.event)
    assert "smoke_started" in log and "smoke_finished" in log
  end

  test "the patient's own probe is preferred to a multi-patient one", %{patient: p} do
    allow_k8s([p])
    fake_session(p, {:probe, "k8s"})
    assert Smoke.executor(p) == "probe:k8s"
    fake_session(p, {:patient, p})
    assert Smoke.executor(p) == :patient
  end

  test "a multi-patient probe that doesn't serve the patient is never used", %{patient: p} do
    # It linked while allowed for p; then the healer's config stopped
    # allowing it for p.
    allow_k8s([p])
    fake_session(p, {:probe, "k8s"})
    allow_k8s(["someone-else"])

    assert Smoke.executor(p) == nil
    assert %{"ok" => false, "error" => error} = smoke(p)
    assert error =~ "no linked probe of #{p} offers smoke_noop"
    assert Healer.Incidents.for_patient(p) == []

    # Nor does the runbook's plan pick it: the smoke incident falls back to
    # the patient's own probe, which isn't there.
    {:ok, i} =
      Healer.Triage.ingest(signal(p, %{kind: :telemetry, source: Smoke.source()}), Smoke.sender())

    incident = Repo.get!(Incident, i)

    assert {:ok, %{name: "heals/smoke", executor: :patient}} =
             Runbooks.match(incident, [Smoke.sender()])
  end

  test "only the built-in smoke runbook picks its executor by patient", %{patient: p} do
    allow_k8s([p])
    fake_session(p, {:probe, "k8s"})
    runbooks = Application.get_env(:healer, :runbooks)
    on_exit(fn -> Application.put_env(:healer, :runbooks, runbooks) end)

    Application.put_env(:healer, :runbooks, [
      %{name: "test/x", patient: p, kind: "crash", source: "x", smoke: true, steps: []}
    ])

    {:ok, i} = Healer.Triage.ingest(signal(p, %{kind: :crash, source: "x"}), "patient:" <> p)
    incident = Repo.get!(Incident, i)

    assert {:ok, %{name: "test/x", executor: :patient}} =
             Runbooks.match(incident, ["patient:" <> p])
  end
end
