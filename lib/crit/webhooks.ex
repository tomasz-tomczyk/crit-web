defmodule Crit.Webhooks do
  @moduledoc """
  Webhook deliveries for service accounts. Delivery itself (signing, the
  SSRF guard, retries) is not built yet; this module only owns the delivery
  log's retention for now.
  """

  import Ecto.Query

  alias Crit.Repo
  alias Crit.WebhookDelivery

  @retention_days 30

  def retention_days, do: @retention_days

  @doc """
  Deletes delivery rows inserted more than `days` days ago, whatever their
  status. Returns `{:ok, count}`.
  """
  def delete_old_deliveries(days \\ @retention_days) when is_integer(days) and days > 0 do
    cutoff = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.truncate(:second)

    {count, _} =
      from(d in WebhookDelivery, where: d.inserted_at < ^cutoff)
      |> Repo.delete_all()

    {:ok, count}
  end
end
