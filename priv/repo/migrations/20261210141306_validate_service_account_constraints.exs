defmodule Crit.Repo.Migrations.ValidateServiceAccountConstraints do
  use Ecto.Migration

  # VALIDATE CONSTRAINT takes SHARE UPDATE EXCLUSIVE, so reads and writes
  # keep going while the existing rows are checked.
  @constraints [
    {"reviews", "reviews_service_account_id_fkey"},
    {"reviews", "reviews_single_owner_check"},
    {"comments", "comments_service_account_id_fkey"},
    {"comments", "comments_response_id_fkey"},
    {"comments", "comments_single_author_check"}
  ]

  def up do
    for {table, name} <- @constraints do
      execute "ALTER TABLE #{table} VALIDATE CONSTRAINT #{name}"
    end
  end

  def down, do: :ok
end
