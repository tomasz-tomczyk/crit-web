defmodule Crit.Webhooks.CleanupWorker do
  @moduledoc """
  Deletes webhook delivery rows older than 30 days, and fails deliveries
  left `pending` with no job to send them (`Crit.Webhooks.fail_stuck_deliveries/1`).

  Scheduled daily by `Oban.Plugins.Cron` (see `config/config.exs`). Oban's
  own pruner removes the jobs; this table is the long-term delivery log.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 3

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    {:ok, stuck} = Crit.Webhooks.fail_stuck_deliveries()

    if stuck > 0,
      do: Logger.info("[Webhooks.CleanupWorker] Failed #{stuck} stuck webhook delivery row(s)")

    case Crit.Webhooks.delete_old_deliveries() do
      {:ok, 0} ->
        Logger.debug("[Webhooks.CleanupWorker] No webhook deliveries to clean up")

      {:ok, count} ->
        Logger.info("[Webhooks.CleanupWorker] Deleted #{count} webhook delivery row(s)")
    end

    :ok
  end
end
