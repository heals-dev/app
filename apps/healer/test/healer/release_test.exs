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

  describe "seed_approvers" do
    alias Healer.Approvals.Approvers

    # An approvers.json entry as heals init writes it, and its token.
    defp entry(id, iterations \\ 1_000) do
      cred = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
      secret = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      salt = :crypto.strong_rand_bytes(16)

      {%{
         "id" => id,
         "name" => "Admin",
         "roles" => ["*=approve", "*=kill_switch"],
         "credential" => cred,
         "salt" => Base.encode64(salt),
         "hash" => Base.encode64(:crypto.pbkdf2_hmac(:sha384, secret, salt, iterations, 48)),
         "iterations" => iterations
       }, "heals_#{cred}_#{secret}"}
    end

    defp file(entries) do
      path = Path.join(System.tmp_dir!(), "approvers-#{System.unique_integer([:positive])}.json")
      File.write!(path, JSON.encode!(%{"version" => 1, "approvers" => entries}))
      on_exit(fn -> File.rm(path) end)
      path
    end

    test "adds approvers it doesn't have, whose tokens then sign in; leaves existing ones" do
      {e, token} = entry("seed-admin")
      path = file([e])

      assert Release.seed_approvers(path, fn _ -> :ok end) == [{"seed-admin", :added}]
      assert {:ok, a, %{method: "token"}} = Approvers.authenticate(token)
      assert a.id == "seed-admin" and a.name == "Admin"
      assert Approvers.kill_switch?(a)

      # Again (every start): left as it is, even once its token is revoked.
      :ok = Approvers.revoke("seed-admin", by: "test")
      assert Release.seed_approvers(path, fn _ -> :ok end) == [{"seed-admin", :exists}]
      assert Approvers.authenticate(token) == :error
    end

    test "does nothing without a file" do
      assert Release.seed_approvers(nil, fn _ -> :ok end) == []
    end

    test "refuses a file that isn't one, and an entry that isn't valid" do
      assert_raise ArgumentError, ~r/not a heals init approvers file/, fn ->
        Release.seed_approvers(file([]) |> tap(&File.write!(&1, "[]")), fn _ -> :ok end)
      end

      {e, _} = entry("seed-weak", 10)

      assert_raise ArgumentError, ~r/invalid_token/, fn ->
        Release.seed_approvers(file([e]), fn _ -> :ok end)
      end

      {e, _} = entry("seed-bad")

      assert_raise ArgumentError, ~r/invalid_token/, fn ->
        Release.seed_approvers(file([%{e | "hash" => "not base64!"}]), fn _ -> :ok end)
      end

      assert Approvers.get("seed-weak") == nil and Approvers.get("seed-bad") == nil
    end

    test "never takes another approver's credential id" do
      {e, _} = entry("seed-one")
      Release.seed_approvers(file([e]), fn _ -> :ok end)

      assert Approvers.import_token("seed-two",
               by: "test",
               credential: e["credential"],
               salt: Base.decode64!(e["salt"]),
               hash: Base.decode64!(e["hash"]),
               iterations: 1_000
             ) == {:error, :exists}

      assert Approvers.import_token("heals", by: "test") == {:error, :invalid_id}
      assert Approvers.import_token("seed-three", by: "") == {:error, :invalid_by}
    end
  end
end
