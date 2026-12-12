defmodule Healer.Approvals.ActiveTokensTest do
  @moduledoc "The in-memory set of active personal-token ids."
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Approvals.{ActiveTokens, Approvers}

  test "issued ids are in it at once; revoked and disabled ones leave it" do
    approver!("alice")
    {:ok, tok} = Approvers.issue_token("alice", by: "test")
    {:ok, cred} = Approvers.token_id(tok)
    assert ActiveTokens.active?(cred)
    refute ActiveTokens.active?(String.duplicate("0", 24))

    :ok = Approvers.revoke("alice", by: "test")
    refute ActiveTokens.active?(cred)

    approver!("alice")
    {:ok, tok} = Approvers.issue_token("alice", by: "test")
    {:ok, cred} = Approvers.token_id(tok)
    assert ActiveTokens.active?(cred)
    :ok = Approvers.disable("alice", by: "test")
    refute ActiveTokens.active?(cred)
  end

  test "a token made active by another node is found by a miss once a second has passed" do
    approver!("alice")
    {:ok, tok} = Approvers.issue_token("alice", by: "test")
    {:ok, cred} = Approvers.token_id(tok)
    :ok = Approvers.revoke("alice", by: "test")
    refute ActiveTokens.active?(cred)

    # Another node gives it back: nothing here calls changed/0.
    Repo.update_all(from(c in Healer.Approvals.Credential, where: c.id == ^cred),
      set: [revoked_at: nil]
    )

    Process.sleep(1_100)
    assert ActiveTokens.active?(cred)
  end

  test "while it does not answer, no id is taken as active" do
    pid = Process.whereis(ActiveTokens)
    :ok = :sys.suspend(pid)

    try do
      task = Task.async(fn -> ActiveTokens.active?("unknown") end)
      assert {:ok, false} = Task.yield(task, 7_000)
    after
      :sys.resume(pid)
    end
  end
end
