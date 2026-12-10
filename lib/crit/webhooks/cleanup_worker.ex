defmodule Crit.Webhooks.CleanupWorker do
  @moduledoc """
  Deletes webhook delivery rows older than 30 days.

  Scheduled daily by `Oban.Plugins.Cron` (see `config/config.exs`). Oban's
  own pruner removes the jobs; this table is the long-term delivery log.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 3

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case Crit.Webhooks.delete_old_deliveries() do
      {:ok, 0} ->
        Logger.debug("[Webhooks.CleanupWorker] No webhook deliveries to clean up")

      {:ok, count} ->
        Logger.info("[Webhooks.CleanupWorker] Deleted #{count} webhook delivery row(s)")
    end

    :ok
  end
end
