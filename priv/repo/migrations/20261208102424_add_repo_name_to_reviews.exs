defmodule Crit.Repo.Migrations.AddRepoNameToReviews do
  use Ecto.Migration

  def change do
    alter table(:reviews) do
      add :repo_name, :string
    end
  end
end
