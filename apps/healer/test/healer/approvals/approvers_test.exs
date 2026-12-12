defmodule Healer.Approvals.ApproversTest do
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Approvals.{Approver, Approvers, CLI, Credential}
  alias Healer.Healing.{IntentEntry, IntentLog}

  @moduletag :capture_log

  describe "scopes and roles" do
    test "globs: * is any run of characters, name/* covers name" do
      assert Approvers.scope_matches?("*", "anything/at/all")
      assert Approvers.scope_matches?("checkout/*", "checkout")
      assert Approvers.scope_matches?("checkout/*", "checkout/production")
      refute Approvers.scope_matches?("checkout/*", "checkout-v2")
      assert Approvers.scope_matches?("checkout", "checkout")
      refute Approvers.scope_matches?("checkout", "checkout/production")
      assert Approvers.scope_matches?("*/production", "checkout/production")
      refute Approvers.scope_matches?("c.eckout", "checkout")
      refute Approvers.scope_matches?(nil, "x")
    end

    test "roles add up; deny-only may see and deny" do
      a = %Approver{
        roles: [
          %{"scope" => "checkout/*", "role" => "approve"},
          %{"scope" => "*", "role" => "deny"}
        ]
      }

      assert Approvers.may?(a, :approve, "checkout/prod")
      refute Approvers.may?(a, :approve, "payments")
      assert Approvers.may?(a, :deny, "payments")
      assert Approvers.may?(a, :view, "payments")
      refute Approvers.may?(%Approver{roles: []}, :view, "payments")
      refute Approvers.kill_switch?(a)

      assert Approvers.kill_switch?(%Approver{
               roles: [%{"scope" => "*", "role" => "kill_switch"}]
             })
    end

    test "parse_roles takes strings and pairs, and refuses anything else" do
      assert {:ok,
              [
                %{"scope" => "a/*", "role" => "approve"},
                %{"scope" => "*", "role" => "kill_switch"}
              ]} =
               Approvers.parse_roles(["a/*=approve", {"*", "kill_switch"}, "a/*=approve"])

      for bad <- [
            ["a"],
            ["a=root"],
            ["a b=approve"],
            ["a=kill_switch"],
            [%{"scope" => "", "role" => "deny"}],
            [42],
            List.duplicate("a=deny", 33),
            :nope
          ],
          do: assert({:error, :invalid_roles} = Approvers.parse_roles(bad))
    end
  end

  describe "approvers" do
    test "save validates, bounds and audits" do
      assert {:error, :invalid_id} = Approvers.save("Bad Id", by: "root")
      assert {:error, :invalid_id} = Approvers.save("heals", by: "root")
      assert {:error, :invalid_by} = Approvers.save("alice", by: "")
      assert {:error, :invalid_relays} = Approvers.save("alice", by: "r", relays: ["No!"])
      assert {:error, :invalid_roles} = Approvers.save("alice", by: "r", roles: ["x"])

      assert {:ok, a} =
               Approvers.save("alice",
                 by: "root",
                 name: "Alice",
                 roles: ["*=deny"],
                 relays: ["oncall"]
               )

      assert a.name == "Alice" and a.relays == ["oncall"]
      assert {:ok, a} = Approvers.save("alice", by: "root", roles: ["*=approve"])
      assert a.name == "Alice" and a.relays == []
      assert Approvers.get("alice").roles == [%{"scope" => "*", "role" => "approve"}]
      assert Approvers.get("BAD") == nil and Approvers.get(nil) == nil

      assert [%{data: %{"approver" => "alice", "by" => "root"}} | _] =
               Repo.all(from e in IntentEntry, where: e.event == "approver_saved")

      assert :ok = IntentLog.verify()
    end

    test "the number of approvers is bounded" do
      now = DateTime.utc_now()

      Repo.insert_all(
        Approver,
        for(
          i <- 1..1_000,
          do: %{id: "a#{i}", name: "a", roles: [], relays: [], inserted_at: now, updated_at: now}
        )
      )

      assert {:error, :too_many} = Approvers.save("one-more", by: "root")
      assert {:ok, _} = Approvers.save("a1", by: "root", name: "still fine")
    end

    test "tokens: issued once, stored as a hash, rotated, revoked, disabled" do
      approver!("alice")
      assert {:error, :not_found} = Approvers.issue_token("nobody", by: "root")
      assert {:error, :invalid_by} = Approvers.issue_token("alice", by: nil)

      {:ok, token} = Approvers.issue_token("alice", by: "root")
      assert token =~ ~r/\Aheals_[0-9a-f]{24}_[A-Za-z0-9_-]{43}\z/
      [cred] = Repo.all(Credential)
      assert cred.method == "token" and byte_size(cred.hash) == 48 and byte_size(cred.salt) == 16
      refute String.contains?(token, Base.encode16(cred.hash, case: :lower))
      refute inspect(cred) =~ Base.encode64(cred.hash)

      assert {:ok, %Approver{id: "alice"}, %{credential: cred_id, method: "token"}} =
               Approvers.authenticate(token)

      assert cred_id == cred.id

      # A wrong secret, an unknown credential, junk.
      [_, id, secret] = Regex.run(~r/\Aheals_([0-9a-f]{24})_(.+)\z/, token)
      flipped = if String.first(secret) == "A", do: "B", else: "A"

      assert :error =
               Approvers.authenticate("heals_#{id}_#{flipped}#{String.slice(secret, 1..-1//1)}")

      assert :error = Approvers.authenticate("heals_#{String.duplicate("0", 24)}_#{secret}")
      assert :error = Approvers.authenticate("nope")
      assert :error = Approvers.authenticate("")
      assert :error = Approvers.authenticate(nil)

      # Rotation revokes the old token.
      {:ok, token2} = Approvers.issue_token("alice", by: "root")
      assert :error = Approvers.authenticate(token)
      assert {:ok, _, _} = Approvers.authenticate(token2)
      assert length(Approvers.credentials("alice")) == 1

      assert :ok = Approvers.revoke("alice", by: "root")
      assert :error = Approvers.authenticate(token2)
      assert {:error, :invalid_id} = Approvers.revoke("Bad Id", by: "root")
      # A mistyped id revokes nothing, and says so (nothing logged either).
      assert {:error, :not_found} = Approvers.revoke("alicee", by: "root")

      {:ok, token3} = Approvers.issue_token("alice", by: "root")
      assert :ok = Approvers.disable("alice", by: "root")
      assert :error = Approvers.authenticate(token3)
      assert Approvers.get("alice") == nil
      assert {:error, :not_found} = Approvers.issue_token("alice", by: "root")
      assert {:error, :not_found} = Approvers.disable("bob", by: "root")

      events =
        Repo.all(from e in IntentEntry, where: is_nil(e.treatment_id), select: e.event)

      assert "approver_token_issued" in events and "approver_tokens_revoked" in events
      assert "approver_disabled" in events
      refute Enum.any?(Repo.all(IntentEntry), &(inspect(&1.data) =~ token3))

      # Saving again enables it.
      {:ok, _} = Approvers.save("alice", by: "root", roles: ["*=approve"])
      assert %Approver{} = Approvers.get("alice")
    end

    test "identity methods are pluggable" do
      approvals = Application.get_env(:healer, :approvals)
      on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)

      defmodule Fixed do
        def authenticate("let-me-in"),
          do: {:ok, %Approver{id: "sso-user"}, %{credential: "sso:1", method: "sso"}}

        # A method that doesn't say how is not taken.
        def authenticate("no-method"), do: {:ok, %Approver{id: "x"}, "x:1"}
        def authenticate(_), do: :error
      end

      Application.put_env(:healer, :approvals, Keyword.put(approvals, :identities, [Fixed]))

      assert {:ok, %Approver{id: "sso-user"}, %{credential: "sso:1"}} =
               Approvers.authenticate("let-me-in")

      assert :error = Approvers.authenticate("no-method")
      assert :error = Approvers.authenticate("other")
    end
  end

  describe "mix healer.approvers" do
    test "add, list, token, revoke, disable" do
      assert {:ok, "No approvers."} = CLI.run(["list"])

      assert {:ok, "Saved: alice (checkout/*=approve *=deny)."} =
               CLI.run(
                 ~w(add alice --by root --name Alice --role checkout/*=approve --role *=deny --relay oncall)
               )

      assert {:error, "Not saved: invalid_roles."} = CLI.run(~w(add bob --by root --role x))
      {:ok, list} = CLI.run(["list"])
      assert list =~ "alice" and list =~ "relays: oncall" and list =~ "active tokens: 0"

      {:ok, text} = CLI.run(~w(token alice --by root))
      assert [_, token] = Regex.run(~r/\n(heals_\S+)\z/, text)
      assert {:ok, _, _} = Approvers.authenticate(token)
      assert {:error, "No token: not_found."} = CLI.run(~w(token bob --by root))

      assert {:ok,
              "Revoked every token and OIDC link of alice; no email sign-in or relays until add."} =
               CLI.run(~w(revoke alice --by root))

      assert {:error, "Not revoked: invalid_by."} = CLI.run(~w(revoke alice))
      assert {:error, "Not revoked: not_found."} = CLI.run(~w(revoke bob --by root))
      assert {:ok, "Disabled: alice."} = CLI.run(~w(disable alice --by root))
      assert {:error, "Not disabled: not_found."} = CLI.run(~w(disable bob --by root))
      {:ok, list} = CLI.run(["list"])
      assert list =~ "disabled"

      assert {:error, "usage" <> _} = CLI.run(["nope"])
      assert {:error, "usage" <> _} = CLI.run(["list", "--bogus"])
    end

    test "the Mix task runs a command" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      Mix.Tasks.Healer.Approvers.run(["list"])
      assert_received {:mix_shell, :info, ["No approvers."]}
      assert_raise Mix.Error, fn -> Mix.Tasks.Healer.Approvers.run(["nope"]) end
    end
  end
end
