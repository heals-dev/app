defmodule Healer.Healing.OrchestrationTest do
  @moduledoc """
  The healing process under load and failure: proposals are considered
  outside it, recorded only once logged, bounded per patient, budgeted from
  approval; the kill switch applies at once and survives a restart.
  """
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Healing
  alias Healer.Healing.{Health, IntentEntry, IntentLog, Treatment}
  alias Healer.ProbeLink.Session
  alias Healer.TestRemedies
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log

  setup %{patient: p} do
    healing = Application.fetch_env!(:healer, :healing)
    runbooks = Application.get_env(:healer, :runbooks)
    log = Application.get_env(:healer, :intent_log)

    # Observe: nothing runs, every proposal is only suggested (or denied).
    Application.put_env(:healer, :healing, Keyword.merge(healing, enabled: true, mode: :observe))

    Application.put_env(:healer, :runbooks, [
      %{
        name: "orch",
        patient: p,
        kind: "crash",
        source: "orch",
        steps: [%{remedy: "bump", params: %{}}]
      }
    ])

    on_exit(fn ->
      Application.put_env(:healer, :healing, healing)
      Application.put_env(:healer, :runbooks, runbooks)
      Application.put_env(:healer, :intent_log, log)
    end)

    session(p)
    %{healing: healing}
  end

  defp session(p) do
    {:ok, d} = HealCore.Remedy.descriptor(TestRemedies.Bump)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: p,
      probe_kind: "fake",
      protocol_version: HealProtocol.version(),
      remedies: [Convert.descriptor_to_wire(d)]
    }

    {:cont, [%{body: {:welcome, _}}], _} =
      Session.handle(%V1.ProbeMessage{body: {:hello, hello}}, Session.new())
  end

  defp crash(p, subject \\ nil) do
    {:ok, _} = Healer.Triage.ingest(signal(p, %{source: "orch", subject: subject}))
    Healing.sync()
  end

  defp put_healing(changes),
    do:
      Application.put_env(
        :healer,
        :healing,
        Keyword.merge(Application.fetch_env!(:healer, :healing), changes)
      )

  defp past(p, state, inserted_min_ago, started_min_ago, principal \\ nil) do
    now = DateTime.utc_now()

    Repo.insert!(%Treatment{
      patient: p,
      principal: principal || "patient:" <> p,
      runbook: "earlier",
      level: 2,
      steps: [],
      state: state,
      decision: "auto",
      inserted_at: DateTime.add(now, -inserted_min_ago * 60, :second),
      started_at: started_min_ago && DateTime.add(now, -started_min_ago * 60, :second)
    })
  end

  test "a proposal the intent log refuses is void, and the healer carries on", %{patient: p} do
    pid = Process.whereis(Healing)
    Application.put_env(:healer, :intent_log, key: nil)
    crash(p)

    assert [%{state: "void", reason: "intent_log_unavailable"}] = Healing.treatments(p)
    assert Process.whereis(Healing) == pid
    refute Repo.exists?(from t in Treatment, where: t.patient == ^p and t.state == "approved")
  end

  test "proposals per patient are bounded, denied ones included", %{patient: p} do
    put_healing(
      limits: %{per_patient: 3, per_fingerprint: 2, proposals_per_patient: 2, window_ms: 600_000}
    )

    past(p, "denied", 1, nil)
    past(p, "denied", 1, nil)
    crash(p)
    assert length(Healing.treatments(p)) == 2
  end

  test "proposals per patient are shared fairly between the senders charged", %{patient: p} do
    put_healing(
      limits: %{per_patient: 3, per_fingerprint: 2, proposals_per_patient: 2, window_ms: 600_000}
    )

    # Another sender's proposals fill the patient's room for the executor...
    past(p, "denied", 1, nil, "ingest:noisy")
    past(p, "denied", 1, nil, "ingest:noisy")

    # ...and the patient's own probe's incident is still proposed for.
    crash(p)
    principal = "patient:" <> p
    assert [%{principal: ^principal}, _, _] = Healing.treatments(p)

    # Past its own share it is skipped, and never past twice the room.
    crash(p, "another")
    assert length(Healing.treatments(p)) == 3
  end

  test "a proposal is charged to an allowed sender with room, not an allowed opener at its cap",
       %{patient: p} do
    put_healing(
      limits: %{per_patient: 3, per_fingerprint: 2, proposals_per_patient: 2, window_ms: 600_000}
    )

    [rb] = Application.get_env(:healer, :runbooks)
    Application.put_env(:healer, :runbooks, [Map.put(rb, :senders, [:patient, :ingest])])

    # A token the runbook allows fills its share and opens the incident...
    past(p, "denied", 1, nil, "ingest:noisy")
    past(p, "denied", 1, nil, "ingest:noisy")
    {:ok, id} = Healer.Triage.ingest(signal(p, %{source: "orch"}), "ingest:noisy")
    Healing.sync()
    assert length(Healing.treatments(p)) == 2

    # ...and the patient's own report of it is still proposed for.
    {:ok, ^id} = Healer.Triage.ingest(signal(p, %{source: "orch"}))
    Healing.sync()
    principal = "patient:" <> p
    assert [%{principal: ^principal}, _, _] = Healing.treatments(p)
  end

  test "a sender's proposals are bounded across patients, so made-up names share one room",
       %{patient: p} do
    put_healing(
      limits: %{
        per_patient: 3,
        per_fingerprint: 2,
        proposals_per_patient: 20,
        proposals_per_principal: 2,
        window_ms: 600_000
      }
    )

    [rb] = Application.get_env(:healer, :runbooks)

    Application.put_env(:healer, :runbooks, [
      %{rb | patient: :any} |> Map.put(:senders, [:ingest])
    ])

    # A token allowed for any patient was charged proposals for four names
    # in the window: twice its room.
    for n <- 1..4, do: past("#{p}-made-up-#{n}", "denied", 1, nil, "ingest:any")

    # A new name gets no room of its own.
    q = p <> "-made-up-5"
    {:ok, _} = Healer.Triage.ingest(signal(q, %{source: "orch"}), "ingest:any")
    Healing.sync()
    assert Healing.treatments(q) == []

    # Another sender's room is its own.
    {:ok, _} = Healer.Triage.ingest(signal(q, %{source: "orch"}), "ingest:other")
    Healing.sync()
    assert [%{principal: "ingest:other"}] = Healing.treatments(q)
  end

  test "budgets count a treatment from its approval, not its proposal", %{patient: p} do
    # Proposed 30 minutes ago (outside the 10-minute window), approved a
    # minute ago: they count.
    for _ <- 1..3, do: past(p, "kept", 30, 1)
    crash(p)

    assert [%{reason: reason} | _] = Healing.treatments(p)
    assert reason =~ "budget"
  end

  test "the heavy part of considering runs outside the healing process", %{patient: p} do
    pid = Process.whereis(Healing)
    :erlang.trace_pattern({Health, :evaluate, 2}, true, [:local])
    :erlang.trace(pid, true, [:call])

    on_exit(fn -> :erlang.trace_pattern({Health, :evaluate, 2}, false, [:local]) end)

    crash(p)
    :erlang.trace(pid, false, [:call])
    assert [_] = Healing.treatments(p)
    refute_received {:trace, ^pid, :call, {Health, :evaluate, _}}
  end

  describe "the kill switch" do
    test "applies at once, even while the healing process is busy" do
      pid = Process.whereis(Healing)
      :ok = :sys.suspend(pid)

      try do
        task = Task.async(fn -> Healing.kill_switch(true, by: "boss") end)
        assert {:ok, :ok} = Task.yield(task, 2_000)
        assert Application.fetch_env!(:healer, :healing)[:kill_switch] == true
      after
        :sys.resume(pid)
      end

      assert :ok = Healing.kill_switch(false, by: "boss")
      assert Application.fetch_env!(:healer, :healing)[:kill_switch] == false
    end

    # A restart that the supervisor doesn't count against its restart
    # intensity (three of those in a few seconds would stop the app).
    defp restart_healing do
      :ok = Supervisor.terminate_child(Healer.Supervisor, Healing)
      {:ok, _} = Supervisor.restart_child(Healer.Supervisor, Healing)
      Healing.sync()
      Application.fetch_env!(:healer, :healing)[:kill_switch]
    end

    test "is restored at boot from the intent log; on if its entry doesn't hold" do
      :ok = Healing.kill_switch(true, by: "boss")
      # A restart with the configured switch off.
      put_healing(kill_switch: false)
      assert restart_healing() == true

      :ok = Healing.kill_switch(false, by: "boss")
      assert restart_healing() == false

      :ok = Healing.kill_switch(false, by: "boss")
      last = Repo.one!(from e in IntentEntry, order_by: [desc: e.seq], limit: 1)
      Repo.query!("ALTER TABLE intent_log DISABLE TRIGGER USER")

      Repo.update_all(from(e in IntentEntry, where: e.seq == ^last.seq),
        set: [data: %{"on" => false, "by" => "forged"}]
      )

      Repo.query!("ALTER TABLE intent_log ENABLE TRIGGER USER")
      assert restart_healing() == true
      put_healing(kill_switch: false)
    end

    defp delete_entry(seq) do
      Repo.query!("ALTER TABLE intent_log DISABLE TRIGGER USER")
      Repo.delete_all(from(e in IntentEntry, where: e.seq == ^seq))
      Repo.query!("ALTER TABLE intent_log ENABLE TRIGGER USER")
    end

    test "stays on at boot when the entry that turned it on was removed" do
      :ok = Healing.kill_switch(false, by: "boss")
      :ok = Healing.kill_switch(true, by: "boss")
      on = Repo.one!(from e in IntentEntry, order_by: [desc: e.seq], limit: 1)
      {:ok, _} = IntentLog.append(Ecto.UUID.generate(), "proposed", %{})
      put_healing(kill_switch: false)

      # The older "off" entry is now the newest kill_switch entry, and its
      # own hash holds; the chain after it doesn't.
      delete_entry(on.seq)
      assert restart_healing() == true
      put_healing(kill_switch: false)
    end

    test "stays on at boot when the only entry that turned it on was removed" do
      {:ok, _} = IntentLog.append(Ecto.UUID.generate(), "proposed", %{})
      :ok = Healing.kill_switch(true, by: "boss")
      on = Repo.one!(from e in IntentEntry, order_by: [desc: e.seq], limit: 1)
      {:ok, _} = IntentLog.append(Ecto.UUID.generate(), "proposed", %{})
      put_healing(kill_switch: false)

      delete_entry(on.seq)
      assert restart_healing() == true
      put_healing(kill_switch: false)
    end

    test "stays on at boot when entries were cut off past the configured anchor" do
      :ok = Healing.kill_switch(false, by: "boss")
      :ok = Healing.kill_switch(true, by: "boss")
      head = IntentLog.head()
      Application.put_env(:healer, :intent_log, Keyword.put(log_config(), :anchor, head))
      put_healing(kill_switch: false)

      # Off the end: only the anchor shows it.
      delete_entry(head.seq)
      assert restart_healing() == true
      put_healing(kill_switch: false)
    end

    test "is restored at boot with the configured anchor reached" do
      :ok = Healing.kill_switch(true, by: "boss")
      :ok = Healing.kill_switch(false, by: "boss")

      Application.put_env(
        :healer,
        :intent_log,
        Keyword.put(log_config(), :anchor, IntentLog.head())
      )

      put_healing(kill_switch: false)
      assert restart_healing() == false
    end

    defp log_config, do: Application.get_env(:healer, :intent_log, [])

    test "a treatment stopped by it doesn't turn it off at the next boot" do
      :ok = Healing.kill_switch(true, by: "boss")
      put_healing(kill_switch: false)

      # An entry of the old executor, which used the same event name for a
      # treatment it stopped: not the operator's record.
      {:ok, _} = IntentLog.append(Ecto.UUID.generate(), "kill_switch", %{step: 1})
      assert restart_healing() == true

      # One of the healer's own that says neither on nor off: stays on.
      :ok = Healing.kill_switch(false, by: "boss")
      {:ok, _} = IntentLog.append(nil, "kill_switch", %{step: 1})
      assert restart_healing() == true
      put_healing(kill_switch: false)
    end

    test "turning it off is refused when it can't be logged; turning it on never is" do
      Application.put_env(:healer, :intent_log, key: nil)
      assert {:error, :not_recorded} = Healing.kill_switch(true, by: "boss")
      assert Application.fetch_env!(:healer, :healing)[:kill_switch] == true
      assert {:error, :not_recorded} = Healing.kill_switch(false, by: "boss")
      assert Application.fetch_env!(:healer, :healing)[:kill_switch] == true
      put_healing(kill_switch: false)
    end
  end
end
