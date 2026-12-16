defmodule Crit.WebhookDelivery do
  @moduledoc """
  One webhook event for a service account and its delivery state. The Oban
  job carries only this row's id; the payload lives here. Rows older than
  30 days are removed by `Crit.Webhooks.CleanupWorker`.
  """

  use Crit.Schema

  schema "webhook_deliveries" do
    field :event, :string
    field :payload, :map
    field :status, Ecto.Enum, values: [:pending, :delivered, :failed], default: :pending
    field :attempts, :integer, default: 0
    field :last_status_code, :integer
    field :last_error, :string
    field :delivered_at, :utc_datetime

    belongs_to :service_account, Crit.ServiceAccount

    timestamps(type: :utc_datetime)
  end

  @doc "Changeset for a new delivery. `service_account_id` is set by the context."
  def create_changeset(delivery, attrs) do
    delivery
    |> cast(attrs, [:event, :payload])
    |> validate_required([:event, :payload, :service_account_id])
    |> validate_length(:event, max: 64)
  end

  @doc "Changeset for recording a delivery attempt."
  def attempt_changeset(delivery, attrs) do
    delivery
    |> cast(attrs, [:status, :attempts, :last_status_code, :last_error, :delivered_at])
    |> update_change(:last_error, &truncate_error/1)
  end

  defp truncate_error(nil), do: nil
  defp truncate_error(error), do: String.slice(error, 0, 1000)
end
