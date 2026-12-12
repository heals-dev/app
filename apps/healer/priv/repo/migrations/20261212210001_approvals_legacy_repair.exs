defmodule Healer.Repo.Migrations.ApprovalsLegacyRepair do
  use Ecto.Migration

  # Rows from before two earlier migrations, repaired:
  #
  # * An approver revoked before approvers.revoked_at existed
  #   (20261212000003) has it NULL, which reads as never revoked, so OIDC
  #   sign-in by email and webhook relays (which rest on that column alone)
  #   would work again. The intent log keeps every revoke
  #   (`approver_tokens_revoked`) and every save that lifts one
  #   (`approver_saved`): an approver whose last revoke has no save after it
  #   is marked revoked at that time, and its not_before raised to it.
  #
  # * An approval given before approval_decisions.credential existed
  #   (20261212000007) has none, so it would count even if it was given with
  #   a personal token replaced since. Such approvals on requests still
  #   pending no longer count (credential "legacy", which names no
  #   credential, so `Healer.Approvals.Approvers.approval_holds?/3` refuses
  #   it). Approvals through the shell (channel iex) and relayed ones have
  #   no credential by design and are kept; requests already decided are
  #   left as they are.
  def change do
    Enum.each(statements(), &execute(&1, "SELECT 1"))
  end

  @doc false
  def statements do
    [
      """
      UPDATE approvers AS a
      SET revoked_at = r.at,
          not_before = GREATEST(COALESCE(a.not_before, r.at), r.at)
      FROM (
        SELECT DISTINCT ON (data->>'approver') data->>'approver' AS approver, at, seq
        FROM intent_log
        WHERE event = 'approver_tokens_revoked' AND treatment_id IS NULL
        ORDER BY data->>'approver', seq DESC
      ) AS r
      WHERE a.id = r.approver
        AND a.revoked_at IS NULL
        AND NOT EXISTS (
          SELECT 1 FROM intent_log AS s
          WHERE s.event = 'approver_saved' AND s.treatment_id IS NULL
            AND s.data->>'approver' = a.id AND s.seq > r.seq
        )
      """,
      # Decisions written before 20261212000007 ran (a second's margin: its
      # time is kept to the second).
      """
      UPDATE approval_decisions AS d
      SET credential = 'legacy'
      FROM approval_requests AS q
      WHERE q.id = d.request_id
        AND q.state = 'pending'
        AND d.decision = 'approve'
        AND d.credential IS NULL
        AND NOT COALESCE(d.relayed, false)
        AND COALESCE(d.channel, '') <> 'iex'
        AND d.at < COALESCE(
          (SELECT inserted_at + interval '1 second' FROM schema_migrations
           WHERE version = 20261212000007),
          now() AT TIME ZONE 'UTC'
        )
      """
    ]
  end
end
