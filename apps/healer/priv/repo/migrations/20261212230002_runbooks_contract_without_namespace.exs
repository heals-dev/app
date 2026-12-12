defmodule Healer.Repo.Migrations.RunbooksContractWithoutNamespace do
  use Ecto.Migration

  # A contract rule counts readings of every namespace of the patient, so a
  # contract runbook (kind vital, source contract/<rule>) that names a
  # namespace in a step's params would act there on a breach seen in any
  # other (Healer.Healing.Runbooks.check/1). The database refuses to store
  # one that can match: an insert, or an update, of a row that isn't
  # retired. NOT VALID: rows stored before are left as they are, so that
  # retiring one still works; the healer refuses to start while one can
  # match (Healer.Learning.Candidates.check_stored/0).
  def up do
    execute """
    ALTER TABLE runbooks ADD CONSTRAINT runbooks_contract_without_namespace CHECK (
      state = 'retired'
      OR kind <> 'vital'
      OR source IS NULL
      OR source NOT LIKE 'contract/%'
      OR NOT jsonb_path_exists(to_jsonb(steps), '$[*].params.namespace')
    ) NOT VALID
    """
  end

  def down do
    execute "ALTER TABLE runbooks DROP CONSTRAINT runbooks_contract_without_namespace"
  end
end
