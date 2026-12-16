defmodule Crit.Repo.Migrations.CreateServiceAccounts do
  use Ecto.Migration

  # New, empty tables: their foreign keys validate instantly, so they are
  # created valid. Only the columns added to the busy `reviews` and `comments`
  # tables use the NOT VALID + VALIDATE pattern (see the later migrations).
  def change do
    create table(:service_accounts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :organization_id,
          references(:organizations, type: :binary_id, on_delete: :delete_all),
          null: false

      add :name, :string, null: false

      add :created_by_user_id,
          references(:users, type: :binary_id, on_delete: :nilify_all)

      add :webhook_url, :text
      add :webhook_secret_encrypted, :binary
      add :webhook_disabled_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:service_accounts, [:organization_id, "lower(name)"],
             name: :service_accounts_organization_id_name_index
           )

    create index(:service_accounts, [:created_by_user_id])

    create table(:service_account_tokens, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :service_account_id,
          references(:service_accounts, type: :binary_id, on_delete: :delete_all),
          null: false

      add :name, :string, null: false
      add :token_hash, :string, null: false
      add :scopes, {:array, :string}, null: false, default: []
      add :expires_at, :utc_datetime
      add :last_used_at, :utc_datetime
      add :revoked_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:service_account_tokens, [:token_hash])
    create index(:service_account_tokens, [:service_account_id])

    # Backs the "expires within 14 days" admin view.
    create index(:service_account_tokens, [:expires_at],
             where: "revoked_at IS NULL AND expires_at IS NOT NULL",
             name: :service_account_tokens_active_expires_at_index
           )

    create constraint(:service_account_tokens, :service_account_tokens_scopes_check,
             check:
               "cardinality(scopes) > 0 AND scopes <@ ARRAY['reviews:read', 'reviews:write', 'reviews:delete', 'comments:read', 'comments:write']::varchar[]"
           )
  end
end
