defmodule Healer.Healing.PolicyReloadTest do
  @moduledoc "Reloading the signed policy file without a restart, and its API."
  use Healer.DataCase, async: false

  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias Healer.Approvals.{Approvers, Router}
  alias Healer.Healing.{IntentEntry, PolicyFile, PolicySignature, Runbooks, Security}
  alias Healer.Incidents.Incident
  alias Healer.Ingest.Throttle

  @moduletag :capture_log

  @v1 %{
    "runbooks" => [
      %{
        "name" => "shop/flush",
        "patient" => "shop",
        "kind" => "crash",
        "source" => "cache",
        "executor" => "patient",
        "steps" => [%{"remedy" => "flush_cache"}]
      }
    ],
    "security_signals" => [%{"sender" => "ingest:falco"}],
    "modes" => %{"shop" => "observe"},
    "quiet_after_ms" => 45_000
  }

  @v2 %{
    "runbooks" => [
      %{
        "name" => "shop/restart",
        "patient" => "shop",
        "kind" => "crash",
        "source" => "worker",
        "executor" => "patient",
        "steps" => [%{"remedy" => "restart_child", "params" => %{"child" => "{{source}}"}}]
      }
    ],
    "security_signals" => [%{"sender" => "ingest:tetragon", "kinds" => ["process"]}],
    "modes" => %{"shop" => "autopilot"},
    "quiet_after_ms" => 120_000
  }

  setup do
    Throttle.reset()

    saved =
      for k <- [:healing, :triage, :runbooks, :policy_file, :policy_pubkey],
          do: {k, Application.get_env(:healer, k)}

    dir = Path.join(System.tmp_dir!(), "heals-reload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    compiled = %{
      runbooks: Application.get_env(:healer, :runbooks),
      modes: Application.fetch_env!(:healer, :healing)[:modes],
      quiet: Application.fetch_env!(:healer, :triage)[:quiet_after_ms]
    }

    on_exit(fn ->
      for {k, v} <- saved,
          do:
            if(v == nil,
              do: Application.delete_env(:healer, k),
              else: Application.put_env(:healer, k, v)
            )

      :persistent_term.erase({PolicyFile, :loaded})
      :persistent_term.erase({PolicyFile, :compiled})
      Throttle.reset()
      File.rm_rf!(dir)
    end)

    pub = Path.join(dir, "policy.pub.json")
    key = new_key(pub)
    path = Path.join(dir, "policy.json")
    signed!(path, JSON.encode!(@v1), key)
    Application.put_env(:healer, :policy_file, path)
    Application.put_env(:healer, :policy_pubkey, pub)
    :ok = PolicyFile.load()

    {:ok, dir: dir, pub: pub, key: key, path: path, compiled: compiled}
  end

  defp new_key(pub) do
    {public, private} = :crypto.generate_key(:mldsa87, [])

    File.write!(
      pub,
      JSON.encode!(%{
        "key_id" => "policy",
        "algorithm" => "ml-dsa-87",
        "public" => Base.encode64(public)
      })
    )

    %{public: public, private: private, key_id: "policy"}
  end

  defp signed!(path, body, key) do
    sig = :crypto.sign(:mldsa87, :none, PolicySignature.message(body), key.private)

    File.write!(path, body)

    File.write!(
      path <> ".sig",
      JSON.encode!(%{
        "format" => "heals-policy-signature-v1",
        "algorithm" => "ml-dsa-87",
        "key_id" => key.key_id,
        "key_sha256" => PolicySignature.fingerprint(key.public),
        "signature" => Base.encode64(sig)
      })
    )
  end

  defp entries(event),
    do: Repo.all(from e in IntentEntry, where: e.event == ^event, order_by: e.seq)

  defp settings do
    healing = Application.fetch_env!(:healer, :healing)

    {Enum.map(Application.get_env(:healer, :runbooks), & &1.name), healing[:security_signals],
     healing[:modes], Application.fetch_env!(:healer, :triage)[:quiet_after_ms]}
  end

  @v1_settings {["shop/flush"], [%{sender: "ingest:falco"}], %{"shop" => :observe}, 45_000}

  test "a newly signed file replaces all four settings, and is recorded", ctx do
    assert settings() == @v1_settings
    old = PolicyFile.loaded().sha256
    body = JSON.encode!(@v2)
    signed!(ctx.path, body, ctx.key)

    assert {:ok, :reloaded, s} = PolicyFile.reload(by: "alice", channel: "test")

    assert settings() ==
             {["shop/restart"], [%{sender: "ingest:tetragon", kinds: ["process"]}],
              %{"shop" => :autopilot}, 120_000}

    assert s.sha256 == Base.encode16(:crypto.hash(:sha256, body), case: :lower)
    assert PolicyFile.loaded() == s
    assert Enum.map(Security.rules(), & &1.sender) |> hd() == "ingest:tetragon"

    [e] = entries("policy_reloaded")

    assert e.data == %{
             "by" => "alice",
             "channel" => "test",
             "file" => ctx.path,
             "old_sha256" => old,
             "sha256" => s.sha256,
             "signed_by" => PolicySignature.fingerprint(ctx.key.public),
             "key_id" => "policy",
             "runbooks" => 1,
             "security_signals" => 1,
             "modes" => 1,
             "runbook_names" => ["shop/restart"]
           }

    # The doctor reports the policy in force.
    assert Healer.Release.doctor(fn _ -> :ok end)["policy"]["sha256"] == s.sha256
  end

  test "a key the new file leaves out is the compiled-in value, not the old file's", ctx do
    signed!(ctx.path, JSON.encode!(%{"runbooks" => []}), ctx.key)
    assert {:ok, :reloaded, _} = PolicyFile.reload(by: "alice")
    {runbooks, rules, modes, quiet} = settings()
    assert runbooks == []
    assert rules == []
    assert modes == ctx.compiled.modes
    assert quiet == ctx.compiled.quiet
  end

  test "a new incident after a reload is matched by the new runbooks", ctx do
    incident = %Incident{patient: "shop", kind: "crash", source: "worker"}
    assert :none = Runbooks.match(incident, ["patient:shop"])
    signed!(ctx.path, JSON.encode!(@v2), ctx.key)
    assert {:ok, :reloaded, _} = PolicyFile.reload(by: "alice")

    assert {:ok, %{name: "shop/restart", steps: [%{params: %{"child" => "worker"}}]}} =
             Runbooks.match(incident, ["patient:shop"])
  end

  test "the same bytes: unchanged, nothing written" do
    assert {:ok, :unchanged, s} = PolicyFile.reload(by: "alice")
    assert s == PolicyFile.loaded()
    assert entries("policy_reloaded") == [] and entries("policy_reload_refused") == []
  end

  describe "refused, the policy in force kept" do
    defp refused(why_re) do
      before = PolicyFile.loaded()
      assert {:error, why} = PolicyFile.reload(by: "bob", channel: "test")
      assert why =~ why_re
      assert settings() == @v1_settings
      assert PolicyFile.loaded() == before
      why
    end

    test "an edit without a new signature", ctx do
      File.write!(ctx.path, JSON.encode!(@v2))
      why = refused(~r/the signature doesn't verify/)
      [e] = entries("policy_reload_refused")
      assert e.data == %{"by" => "bob", "channel" => "test", "reason" => why}
      refute why =~ "tetragon"
    end

    test "a new policy key (signed by it, its public key in place)", ctx do
      other = new_key(ctx.pub)
      signed!(ctx.path, JSON.encode!(@v2), other)
      refused(~r/the policy public key changed since start .*: a new policy key needs a restart/)
    end

    test "signed but not JSON, or with an invalid runbook", ctx do
      signed!(ctx.path, "{", ctx.key)
      refused(~r/not JSON/)

      bad = put_in(@v2, ["runbooks", Access.at(0), "executor"], "ingest")
      signed!(ctx.path, JSON.encode!(bad), ctx.key)
      refused(~r/runbooks\[0\]\.executor/)
    end

    test "a missing file, signature or key", ctx do
      File.rm!(ctx.path <> ".sig")
      refused(~r/no signature/)
      File.rm!(ctx.path)
      refused(~r/no such file/)
      File.rm!(ctx.pub)
      refused(~r/policy public key .*: no such file/)
    end

    test "too many security rules with the ingest tokens'", ctx do
      rules = for i <- 1..64, do: %{"sender" => "ingest:s#{i}"}
      ingest = Application.get_env(:healer, :http_ingest)
      on_exit(fn -> Application.put_env(:healer, :http_ingest, ingest) end)

      Application.put_env(
        :healer,
        :http_ingest,
        Keyword.put(ingest, :tokens, [
          %{token: String.duplicate("t", 32), patients: :any, security: true}
        ])
      )

      signed!(ctx.path, JSON.encode!(%{"security_signals" => rules}), ctx.key)
      refused(~r/too many rules/)
    end

    test "no policy file at start" do
      :persistent_term.erase({PolicyFile, :loaded})
      assert {:error, why} = PolicyFile.reload(by: "bob")
      assert why =~ "no policy file was loaded at start"
    end

    test "a refusal is written at most 5 times at once per approver" do
      Application.put_env(:healer, :policy_pubkey, "/nonexistent")
      for _ <- 1..8, do: assert({:error, _} = PolicyFile.reload(by: "bob"))
      assert length(entries("policy_reload_refused")) == 5
      assert {:error, _} = PolicyFile.reload(by: "carol")
      assert length(entries("policy_reload_refused")) == 6
    end

    test "who asked is required" do
      assert {:error, "who asked is required (by:)"} = PolicyFile.reload([])
    end
  end

  describe "POST /v1/policy/reload" do
    defp call(token) do
      conn(:post, "/v1/policy/reload", "{}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Router.call(Router.init([]))
    end

    defp token(id, roles) do
      approver!(id, roles)
      {:ok, token} = Approvers.issue_token(id, by: "test")
      token
    end

    test "needs the policy_reload role", ctx do
      signed!(ctx.path, JSON.encode!(@v2), ctx.key)
      assert %{status: 403} = call(token("alice", ["*=approve", "*=kill_switch"]))
      assert settings() == @v1_settings

      conn = call(token("ops", ["*=policy_reload"]))
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert %{"reloaded" => true, "runbooks" => 1, "sha256" => sha} = body
      assert sha == PolicyFile.loaded().sha256
      assert [%{data: %{"by" => "ops", "channel" => "api"}}] = entries("policy_reloaded")

      conn = call(token("ops2", ["*=policy_reload"]))
      assert %{"reloaded" => false} = Jason.decode!(conn.resp_body)
    end

    test "a refusal is 409 with its reason", ctx do
      File.write!(ctx.path, JSON.encode!(@v2))
      conn = call(token("ops", ["*=policy_reload"]))
      assert conn.status == 409
      assert %{"error" => "policy_refused", "reason" => reason} = Jason.decode!(conn.resp_body)
      assert reason =~ "the signature doesn't verify"
    end

    test "the role is for scope * only" do
      assert {:error, :invalid_roles} = Approvers.parse_roles(["shop=policy_reload"])
      assert {:ok, _} = Approvers.parse_roles(["*=policy_reload"])
    end
  end
end
