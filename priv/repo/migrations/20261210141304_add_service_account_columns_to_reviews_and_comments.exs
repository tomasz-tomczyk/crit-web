defmodule Crit.Repo.Migrations.AddServiceAccountColumnsToReviewsAndComments do
  use Ecto.Migration

  # `reviews` and `comments` are busy tables. The FKs and CHECKs are added
  # NOT VALID here (no full-table scan under a heavy lock) and validated in
  # the next migration. Adding nullable columns, and a boolean with a constant
  # default, only touches the catalog.
  def change do
    alter table(:reviews) do
      add :service_account_id,
          references(:service_accounts,
            type: :binary_id,
            on_delete: :nilify_all,
            validate: false
          )
    end

    alter table(:comments) do
      add :service_account_id,
          references(:service_accounts,
            type: :binary_id,
            on_delete: :nilify_all,
            validate: false
          )

      add :pending, :boolean, null: false, default: false

      add :response_id,
          references(:review_responses,
            type: :binary_id,
            on_delete: :nilify_all,
            validate: false
          )
    end

    create constraint(:reviews, :reviews_single_owner_check,
             check: "num_nonnulls(user_id, service_account_id) <= 1",
             validate: false
           )

    create constraint(:comments, :comments_single_author_check,
             check: "num_nonnulls(user_id, service_account_id) <= 1",
             validate: false
           )
  end
end
