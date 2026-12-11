defmodule Healer.Repo.Migrations.Learning do
  use Ecto.Migration

  # Phase 4, learning down the ladder (Healer.Learning). Additive only.
  #
  # * treatments: who proposed a treatment (a runbook, or an operator; later an
  #   agent), and advisory notes from similar past incidents.
  # * incident_reports: the Scribe's post-incident report, one per incident,
  #   immutable once written except for `summary`, which may be set once (a
  #   later agent-written summary).
  # * runbook_candidates: kept, human-approved treatments that could become a
  #   runbook; one per trigger and steps.
  # * runbooks: runbooks kept in the database (learned ones, promoted by a
  #   human), loaded next to the config runbooks.
  def up do
    alter table(:treatments) do
      add :origin, :string, null: false, default: "runbook"
      add :proposed_by, :string
      add :advice, :text
    end

    create index(:treatments, [:runbook, :inserted_at])
    create index(:treatments, [:incident_id])

    create table(:incident_reports, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :incident_id, :binary_id, null: false
      add :patient, :string, null: false
      add :fingerprint, :string, null: false
      add :outcome, :string, null: false
      add :report, :map, null: false
      add :summary, :text
      add :written_at, :utc_datetime_usec, null: false
    end

    create unique_index(:incident_reports, [:incident_id])
    create index(:incident_reports, [:patient, :written_at])

    execute """
    CREATE FUNCTION heals_incident_reports_immutable() RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'UPDATE'
         AND OLD.summary IS NULL AND NEW.summary IS NOT NULL
         AND NEW.id = OLD.id AND NEW.incident_id = OLD.incident_id
         AND NEW.patient = OLD.patient AND NEW.fingerprint = OLD.fingerprint
         AND NEW.outcome = OLD.outcome AND NEW.report = OLD.report
         AND NEW.written_at = OLD.written_at THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'incident_reports are immutable (summary may be set once)';
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER incident_reports_no_change BEFORE UPDATE OR DELETE ON incident_reports
    FOR EACH ROW EXECUTE FUNCTION heals_incident_reports_immutable()
    """

    execute """
    CREATE TRIGGER incident_reports_no_truncate BEFORE TRUNCATE ON incident_reports
    FOR EACH STATEMENT EXECUTE FUNCTION heals_incident_reports_immutable()
    """

    create table(:runbook_candidates, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :patient, :string, null: false
      add :kind, :string, null: false
      add :source, :string, null: false
      add :subject, :string
      add :steps, {:array, :map}, null: false
      add :steps_hash, :string, null: false
      add :executor, :string, null: false
      add :senders, {:array, :string}, null: false
      add :level, :integer, null: false
      add :reversible, :boolean, null: false
      add :state, :string, null: false, default: "pending"
      add :kept_count, :integer, null: false, default: 0
      add :evidence, {:array, :binary_id}, null: false, default: []
      add :decided_by, :string
      add :decided_at, :utc_datetime_usec
      add :runbook, :string
      timestamps(type: :utc_datetime_usec)
    end

    # One candidate per trigger and steps; a subject may be absent.
    execute """
    CREATE UNIQUE INDEX runbook_candidates_one_per_trigger ON runbook_candidates
    (patient, kind, source, COALESCE(subject, ''), steps_hash)
    """

    create index(:runbook_candidates, [:state, :patient])

    create table(:runbooks, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :patient, :string, null: false
      add :kind, :string, null: false
      add :source, :string
      add :subject, :string
      add :reason, :string
      add :steps, {:array, :map}, null: false
      add :executor, :string, null: false
      add :senders, {:array, :string}, null: false
      add :origin, :string, null: false
      add :state, :string, null: false
      add :candidate_id, :binary_id
      add :promoted_by, :string
      add :state_changed_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:runbooks, [:name])
    create index(:runbooks, [:state])
  end

  def down do
    drop table(:runbooks)
    drop table(:runbook_candidates)
    execute "DROP TRIGGER incident_reports_no_truncate ON incident_reports"
    execute "DROP TRIGGER incident_reports_no_change ON incident_reports"
    execute "DROP FUNCTION heals_incident_reports_immutable()"
    drop table(:incident_reports)
    drop index(:treatments, [:incident_id])
    drop index(:treatments, [:runbook, :inserted_at])

    alter table(:treatments) do
      remove :advice
      remove :proposed_by
      remove :origin
    end
  end
end
