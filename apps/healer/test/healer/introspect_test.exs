defmodule Healer.IntrospectTest do
  @moduledoc "End to end: a real BEAM probe connects over gRPC and the healer asks it questions."
  use Healer.DataCase, async: false

  alias Healer.Introspect
  alias Healer.ProbeLink.Session
  alias Heals.V1

  @moduletag :capture_log
  @port 17_446

  setup %{patient: p} do
    start_supervised!(
      {GRPC.Server.Supervisor,
       servers: [Healer.ProbeLink.Server],
       port: @port,
       start_server: true,
       adapter_opts: [ip: {127, 0, 0, 1}]}
    )

    start_supervised!(
      {HealProbe, patient: p, healer: "127.0.0.1:#{@port}", insecure_loopback: true, flush_ms: 20}
    )

    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end, 5_000)
    :ok
  end

  test "asks a connected probe about its VM and its busiest processes", %{patient: p} do
    assert {:ok, %{"process_count" => n, "memory" => %{"total" => total}}} =
             Introspect.query(p, "vm")

    assert n > 0 and total > 0
    assert is_integer(n) and is_integer(total)

    assert {:ok, %{"by" => "memory", "processes" => [_, _, _]}} =
             Introspect.query(p, "top_processes", %{"limit" => 3})
  end

  test "heals doctor --smoke: a read-only round trip over the probe link", %{patient: p} do
    assert %{"ok" => true, "patient" => ^p, "otp_release" => otp} =
             Healer.Release.smoke(p, fn _ -> :ok end)

    assert otp == System.otp_release()

    assert %{"ok" => false, "error" => ":no_probe"} =
             Healer.Release.smoke("no-such-patient", fn _ -> :ok end)
  end

  test "the probe's own refusals come back as errors", %{patient: p} do
    assert {:error, {:probe, "limit must be 1-50"}} =
             Introspect.query(p, "top_processes", %{"limit" => 999})
  end

  test "queries the probe didn't offer, and patients with no probe, are errors", %{patient: p} do
    assert {:error, :unsupported_query} = Introspect.query(p, "get_state")
    assert {:error, :no_probe} = Introspect.query("nobody", "vm")
  end

  test "a probe that doesn't answer in time is a timeout", %{patient: p} do
    link = Process.whereis(HealProbe.Link)
    :sys.suspend(link)
    on_exit(fn -> if Process.alive?(link), do: :sys.resume(link) end)

    assert {:error, :timeout} = Introspect.query(p, "vm", %{}, 200)
    :sys.resume(link)
  end

  test "connected probes are listed with what they offer", %{patient: p} do
    assert [%{patient: ^p, probe_kind: "beam", queries: queries}] =
             Enum.filter(Introspect.probes(), &(&1.patient == p))

    assert "top_processes" in queries
  end

  test "an answer for a query this patient wasn't asked is dropped", %{patient: p} do
    {:ok, _} = Registry.register(Healer.QueryRegistry, "q-other", "another-patient")
    session = %Session{patient: p, state: :ready}

    msg = %V1.ProbeMessage{
      body: {:query_result, %V1.QueryResult{query_id: "q-other", ok: true}}
    }

    assert {:cont, [], _} = Session.handle(msg, session)
    refute_receive {:query_result, "q-other", _}, 100
  end

  test "a closed stream is reported, not raised", %{patient: p} do
    [{_pid, meta}] = Registry.lookup(Healer.SessionRegistry, p)
    stop_supervised!(HealProbe)
    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) == [] end, 5_000)

    # Push to the stream the probe just closed.
    {:ok, _} = Registry.register(Healer.SessionRegistry, p, Map.put(meta, :queries, ["vm"]))
    assert {:error, reason} = Introspect.query(p, "vm", %{}, 300)
    assert reason in [:stream_closed, :timeout]
  end
end
