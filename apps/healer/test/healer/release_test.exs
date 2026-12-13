defmodule Healer.ReleaseTest do
  use Healer.DataCase

  alias Healer.Healing.IntentLog
  alias Healer.Release

  test "migrate runs with nothing left to migrate" do
    assert Release.migrate() == :ok
  end

  test "health is :ok while the healer and its database run" do
    assert Release.health() == :ok
  end

  test "doctor prints one JSON line of what heals doctor checks" do
    {:ok, _} = IntentLog.append(nil, "release_test", %{})

    {:ok, pid} = Agent.start_link(fn -> nil end)

    report = Release.doctor(fn line -> Agent.update(pid, fn _ -> line end) end)
    printed = JSON.decode!(Agent.get(pid, & &1))

    assert printed == report
    assert report["database"] == %{"ok" => true}
    assert %{"ok" => true, "seq" => seq, "head" => head} = report["intent_log"]
    assert seq >= 1 and byte_size(head) == 96
    assert report["kill_switch"] == false
    assert report["signing_key"] == true
    assert is_list(report["probes"])

    assert report["listeners"]["approvals_api"] == %{
             "ip" => "127.0.0.1",
             "port" => 7490,
             "tls" => false
           }
  end

  test "doctor lists connected probes" do
    {:ok, _} =
      Registry.register(Healer.SessionRegistry, "release-test", %{
        session_id: "s",
        probe_kind: :beam,
        connected_at: ~U[2026-12-13 00:00:00Z]
      })

    report = Release.doctor(fn _ -> :ok end)

    assert %{"patient" => "release-test", "kind" => "beam", "connected_at" => at} =
             Enum.find(report["probes"], &(&1["patient"] == "release-test"))

    assert at =~ "2026-12-13"
  end

  test "doctor reports a broken intent log" do
    Repo.query!("ALTER TABLE intent_log DISABLE TRIGGER USER")
    {:ok, e} = IntentLog.append(nil, "release_test", %{})
    Repo.query!("UPDATE intent_log SET event = 'changed' WHERE seq = $1", [e.seq])
    Repo.query!("ALTER TABLE intent_log ENABLE TRIGGER USER")

    report = Release.doctor(fn _ -> :ok end)
    assert %{"ok" => false, "error" => error} = report["intent_log"]
    assert error =~ "broken_at"
  end
end
