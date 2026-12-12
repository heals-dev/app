defmodule Healer.Approvals.ActiveTokensTest do
  @moduledoc "The in-memory set of active personal-token ids."
  use Healer.DataCase, async: false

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
