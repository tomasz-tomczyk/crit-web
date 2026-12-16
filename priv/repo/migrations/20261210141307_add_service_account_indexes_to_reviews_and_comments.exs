defmodule Crit.Repo.Migrations.AddServiceAccountIndexesToReviewsAndComments do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists index(:reviews, [:service_account_id],
                           where: "service_account_id IS NOT NULL",
                           concurrently: true
                         )

    create_if_not_exists index(:comments, [:service_account_id],
                           where: "service_account_id IS NOT NULL",
                           concurrently: true
                         )

    create_if_not_exists index(:comments, [:response_id],
                           where: "response_id IS NOT NULL",
                           concurrently: true
                         )

    # A caller's drafts on a review.
    create_if_not_exists index(:comments, [:review_id, :user_id],
                           where: "pending",
                           name: :comments_pending_review_id_user_id_index,
                           concurrently: true
                         )
  end
end
