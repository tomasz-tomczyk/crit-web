defmodule Crit.Repo.Migrations.AddSyncFieldsToReviewResponses do
  use Ecto.Migration

  # `external_id` is the CLI's local response id. `crit share` sends local
  # responses with it, and the server upserts on [review_id, external_id], so
  # re-sharing is idempotent. `origin` says where the response was submitted:
  # "web" (this server) or "local" (imported from the CLI).
  #
  # review_responses is new and small, so a plain index build is fine here.
  # Postgres treats NULLs as distinct, so web responses (no external_id) never
  # collide.
  def change do
    alter table(:review_responses) do
      add :external_id, :string
      add :origin, :string, null: false, default: "web"
    end

    create unique_index(:review_responses, [:review_id, :external_id])

    create constraint(:review_responses, :review_responses_origin_check,
             check: "origin IN ('web', 'local')"
           )
  end
end
