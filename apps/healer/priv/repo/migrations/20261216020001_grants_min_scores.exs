defmodule Healer.Repo.Migrations.GrantsMinScores do
  use Ecto.Migration

  # M5: a grant that covers agent proposals names the eval scores the
  # agents' model must have (Healer.Grants).
  def change do
    alter table(:grants) do
      add :min_scores, :map
    end
  end
end
