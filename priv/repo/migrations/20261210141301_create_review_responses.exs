defmodule Crit.Repo.Migrations.CreateReviewResponses do
  use Ecto.Migration

  # A response has exactly one author, so both author FKs cascade on delete.
  # `nilify_all` would break the "exactly one author" check and make the
  # user or service-account delete fail.
  def change do
    create table(:review_responses, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :review_id, references(:reviews, type: :binary_id, on_delete: :delete_all), null: false

      add :review_round, :integer, null: false
      add :state, :string, null: false
      add :body, :text
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all)

      add :service_account_id,
          references(:service_accounts, type: :binary_id, on_delete: :delete_all)

      add :submitted_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime)
    end

    create index(:review_responses, [:review_id, :review_round])
    create index(:review_responses, [:user_id])
    create index(:review_responses, [:service_account_id])

    create constraint(:review_responses, :review_responses_state_check,
             check: "state IN ('commented', 'approved', 'changes_requested')"
           )

    create constraint(:review_responses, :review_responses_one_author_check,
             check: "num_nonnulls(user_id, service_account_id) = 1"
           )
  end
end
