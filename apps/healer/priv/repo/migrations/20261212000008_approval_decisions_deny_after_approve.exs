defmodule Healer.Repo.Migrations.ApprovalDecisionsDenyAfterApprove do
  use Ecto.Migration

  # One approval and one denial per approver and request: an approver who
  # approved (or in whose name someone approved) may still deny, which ends
  # the request (Healer.Approvals).
  def change do
    drop unique_index(:approval_decisions, [:request_id, :approver_id])
    create unique_index(:approval_decisions, [:request_id, :approver_id, :decision])
  end
end
