defmodule Healer.Repo.Migrations.Grants do
  use Ecto.Migration

  # Grants (Healer.Grants): standing approvals people sign, scoped and
  # time-boxed. A treatment one covers names it; an approval may ask for a
  # case grant.
  def change do
    create table(:grants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      add :state, :string, null: false
      add :patients, {:array, :string}, null: false
      add :excluded, {:array, :string}, null: false, default: []
      add :remedies, {:array, :string}, null: false, default: []
      add :max_level, :integer
      add :forward_only, :boolean, null: false, default: false
      add :trigger, :map
      add :plan_hash, :string
      add :executor, :string
      add :proposers, {:array, :string}, null: false
      add :until, :utc_datetime_usec, null: false
      add :max_heals, :integer, null: false
      add :heals, :integer, null: false, default: 0
      add :required, :integer, null: false, default: 1
      add :signed_by, {:array, :map}, null: false, default: []
      add :reason, :string
      add :request_id, :binary_id
      add :ended_at, :utc_datetime_usec
      add :ended_reason, :string
      timestamps(type: :utc_datetime_usec)
    end

    create index(:grants, [:state])

    alter table(:treatments) do
      add :grant_id, :binary_id
    end

    create index(:treatments, [:grant_id])

    alter table(:approval_decisions) do
      add :grant, :map
    end
  end
end
