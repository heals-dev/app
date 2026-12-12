defmodule Healer.Repo.Migrations.ApprovalsMovedLinksRepair do
  use Ecto.Migration

  # The not_before repair (20261212220101) reaches a credential only through
  # its present approver. An OIDC link that `link_oidc` moved from approver A
  # to B after A was revoked or disabled (the move clears revoked_at, and the
  # 20261212000007 backfill skipped the row) kept not_before NULL, so a token
  # issued before A's revocation signs in as B.
  #
  # From the intent log: each `approver_oidc_linked` entry says which
  # approver held the credential from then until the credential's next one.
  # A credential's not_before is raised to the latest revoke
  # (`approver_tokens_revoked`) or disable (`approver_disabled`) of any
  # approver while that approver held it. Never lowered.
  def change do
    Enum.each(statements(), &execute(&1, "SELECT 1"))
  end

  @doc false
  def statements do
    [
      """
      WITH links AS (
        SELECT data->>'credential' AS credential, data->>'approver' AS approver, at,
               lead(at) OVER (PARTITION BY data->>'credential' ORDER BY seq) AS until
        FROM intent_log
        WHERE event = 'approver_oidc_linked' AND treatment_id IS NULL
      ),
      held AS (
        SELECT l.credential, max(r.at) AS at
        FROM links AS l
        JOIN intent_log AS r
          ON r.event IN ('approver_tokens_revoked', 'approver_disabled')
         AND r.treatment_id IS NULL
         AND r.data->>'approver' = l.approver
         AND r.at >= l.at
         AND (l.until IS NULL OR r.at < l.until)
        GROUP BY l.credential
      )
      UPDATE approver_credentials AS c
      SET not_before = h.at
      FROM held AS h
      WHERE c.id = h.credential
        AND (c.not_before IS NULL OR c.not_before < h.at)
      """
    ]
  end
end
