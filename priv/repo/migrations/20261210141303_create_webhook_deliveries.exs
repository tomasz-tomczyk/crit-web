defmodule Crit.Repo.Migrations.CreateWebhookDeliveries do
  use Ecto.Migration

  def change do
    create table(:webhook_deliveries, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :service_account_id,
          references(:service_accounts, type: :binary_id, on_delete: :delete_all),
          null: false

      add :event, :string, null: false
      add :payload, :map, null: false
      add :status, :string, null: false, default: "pending"
      add :attempts, :integer, null: false, default: 0
      add :last_status_code, :integer
      add :last_error, :text
      add :delivered_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    # Delivery log per service account, newest first.
    create index(:webhook_deliveries, [:service_account_id, "inserted_at DESC"])
    # 30-day cleanup.
    create index(:webhook_deliveries, [:inserted_at])

    create constraint(:webhook_deliveries, :webhook_deliveries_status_check,
             check: "status IN ('pending', 'delivered', 'failed')"
           )
  end
end
