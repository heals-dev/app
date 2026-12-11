defmodule Healer.Repo.Migrations.IntentLogAppendOnly do
  use Ecto.Migration

  # The intent log is append-only in the database too: UPDATE, DELETE and
  # TRUNCATE raise. Entries also record how their hash was made: "sha384"
  # (before this migration) or "hmac-sha384" (keyed, Healer.Healing.IntentLog).
  def up do
    alter table(:intent_log) do
      add :alg, :string, null: false, default: "sha384"
    end

    execute """
    CREATE FUNCTION heals_intent_log_append_only() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'intent_log is append-only';
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER intent_log_no_change BEFORE UPDATE OR DELETE ON intent_log
    FOR EACH ROW EXECUTE FUNCTION heals_intent_log_append_only()
    """

    execute """
    CREATE TRIGGER intent_log_no_truncate BEFORE TRUNCATE ON intent_log
    FOR EACH STATEMENT EXECUTE FUNCTION heals_intent_log_append_only()
    """
  end

  def down do
    execute "DROP TRIGGER intent_log_no_truncate ON intent_log"
    execute "DROP TRIGGER intent_log_no_change ON intent_log"
    execute "DROP FUNCTION heals_intent_log_append_only()"

    alter table(:intent_log) do
      remove :alg
    end
  end
end
