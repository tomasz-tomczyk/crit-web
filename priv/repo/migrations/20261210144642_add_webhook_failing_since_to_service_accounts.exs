defmodule Crit.Repo.Migrations.AddWebhookFailingSinceToServiceAccounts do
  use Ecto.Migration

  # When the current run of failed webhook deliveries started. Cleared by a
  # successful delivery; once it is 3 days old the webhook is disabled.
  def change do
    alter table(:service_accounts) do
      add :webhook_failing_since, :utc_datetime
    end
  end
end
