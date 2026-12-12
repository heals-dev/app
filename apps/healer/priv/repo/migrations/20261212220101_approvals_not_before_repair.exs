defmodule Healer.Repo.Migrations.ApprovalsNotBeforeRepair do
  use Ecto.Migration

  # The not_before backfill (20261212000007) copied it only from revoked_at
  # and disabled_at values still set, and the legacy repair
  # (20261212210001) skips approvers saved after their last revoke and
  # reads no disable. So an approver revoked or disabled and then restored
  # (`save`, which clears both columns) before the upgrade has not_before
  # NULL, which reads as never revoked: an OIDC token issued before the
  # revocation, or a relayed or shell approval given before it, would
  # count again. The same for its OIDC links given back (`link_oidc`).
  #
  # From the intent log, which keeps every revoke
  # (`approver_tokens_revoked`) and disable (`approver_disabled`):
  # not_before is raised to the latest of them for each approver, also when
  # a save follows (revoked_at stays as it is), and on each of its
  # credentials that existed then. Never lowered.
  def change do
    Enum.each(statements(), &execute(&1, "SELECT 1"))
  end

  @doc false
  def statements do
    last = """
    SELECT data->>'approver' AS approver, max(at) AS at
    FROM intent_log
    WHERE event IN ('approver_tokens_revoked', 'approver_disabled') AND treatment_id IS NULL
    GROUP BY data->>'approver'
    """

    [
      """
      UPDATE approvers AS a
      SET not_before = GREATEST(COALESCE(a.not_before, r.at), r.at)
      FROM (#{last}) AS r
      WHERE a.id = r.approver
        AND (a.not_before IS NULL OR a.not_before < r.at)
      """,
      """
      UPDATE approver_credentials AS c
      SET not_before = GREATEST(COALESCE(c.not_before, r.at), r.at)
      FROM (#{last}) AS r
      WHERE c.approver_id = r.approver
        AND c.inserted_at <= r.at
        AND (c.not_before IS NULL OR c.not_before < r.at)
      """
    ]
  end
end
