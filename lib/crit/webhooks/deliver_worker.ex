defmodule Crit.Webhooks.DeliverWorker do
  @moduledoc """
  Sends one webhook delivery (`Crit.WebhookDelivery`). The job args hold only
  `delivery_id`; the payload is in the row and the secret on the service
  account (encrypted), so neither appears in `oban_jobs`.

  Each attempt:

    1. runs the SSRF guard again (`Crit.Webhooks.URLGuard.check/1`) and
       connects to the address it returned, with Host and TLS SNI set to
       the hostname, so DNS can't change the target after the check;
    2. POSTs the JSON body, signed (`Crit.Webhooks.sign/3`), with
       `redirect: false`, a 5 s connect and 10 s receive timeout, reading
       at most 64 KB of the response (the body is never stored or shown);
    3. maps the result: 2xx done; 4xx other than 408 and 429 discarded;
       anything else (3xx, 408, 429, 5xx, timeouts, refused addresses)
       retried, up to 8 attempts over about a day (`backoff/1`).

  Delivery is at least once: a crash after the receiver answered 2xx but
  before the row is updated sends it again with the same `X-Crit-Delivery`.
  """

  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 8,
    unique: [
      period: :infinity,
      fields: [:worker, :queue, :args],
      keys: [:delivery_id],
      states: :incomplete
    ]

  require Logger

  alias Crit.{ServiceAccount, WebhookDelivery, Webhooks}
  alias Crit.Webhooks.URLGuard

  @connect_timeout 5_000
  @receive_timeout 10_000
  @max_response_bytes 64 * 1024
  @user_agent "Crit-Webhooks/1"

  # Seconds to wait after attempts 1..7: 1m, 5m, 15m, 1h, 3h, 6h, 13h
  # (about 23.5 hours in all), with up to 10% jitter.
  @backoff [60, 300, 900, 3_600, 10_800, 21_600, 46_800]

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) do
    base = Enum.at(@backoff, attempt - 1, List.last(@backoff))
    base + :rand.uniform(div(base, 10) + 1) - 1
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(30)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => id}} = job) do
    case Webhooks.get_pending_delivery(id) do
      # Deleted, already delivered, or failed when the webhook was disabled.
      nil -> :ok
      delivery -> deliver_or_record(job, delivery)
    end
  end

  # An exception on the last attempt would leave the row pending for good:
  # record it as failed, then let Oban see the error.
  defp deliver_or_record(job, delivery) do
    deliver(job, delivery)
  rescue
    exception ->
      if job.attempt >= job.max_attempts do
        Webhooks.record_skipped(
          delivery,
          job.attempt,
          "crashed: " <> Exception.message(exception)
        )
      end

      reraise exception, __STACKTRACE__
  end

  defp deliver(job, %WebhookDelivery{service_account: service_account} = delivery) do
    with :ok <- check_enabled(service_account, delivery),
         {:ok, url} <- webhook_url(service_account),
         {:ok, secret} <- webhook_secret(service_account) do
      case URLGuard.check(url) do
        {:ok, target} -> post(job, delivery, target, secret)
        {:error, message} -> fail(job, delivery, %{last_error: "refused: URL #{message}"})
      end
    else
      {:skip, message} ->
        {:ok, _} = Webhooks.record_skipped(delivery, job.attempt, message)
        {:cancel, message}

      {:error, message} ->
        cancel(job, delivery, %{last_error: message})
    end
  end

  # A disabled webhook sends nothing but test events (an admin checking the
  # receiver before turning it back on).
  defp check_enabled(%ServiceAccount{webhook_disabled_at: nil}, _delivery), do: :ok
  defp check_enabled(_service_account, %WebhookDelivery{event: "ping"}), do: :ok
  defp check_enabled(_service_account, _delivery), do: {:skip, "webhook disabled"}

  defp webhook_url(%ServiceAccount{webhook_url: url}) when is_binary(url), do: {:ok, url}
  defp webhook_url(_), do: {:skip, "no webhook URL"}

  defp webhook_secret(%ServiceAccount{webhook_secret_encrypted: encrypted}) do
    case Webhooks.decrypt_secret(encrypted) do
      {:ok, secret} -> {:ok, secret}
      :error -> {:error, "the signing secret can't be read; rotate it"}
    end
  end

  defp post(job, delivery, target, secret) do
    body = Jason.encode!(delivery.payload)
    timestamp = System.system_time(:second)

    headers = [
      {"host", host_header(target)},
      {"content-type", "application/json"},
      {"user-agent", @user_agent},
      {"x-crit-event", delivery.event},
      {"x-crit-delivery", delivery.id},
      {"x-crit-timestamp", Integer.to_string(timestamp)},
      {"x-crit-signature-256", Webhooks.sign(secret, timestamp, body)}
    ]

    options =
      [
        method: :post,
        url: pinned_url(target),
        headers: headers,
        body: body,
        connect_options: [hostname: target.host, timeout: @connect_timeout],
        receive_timeout: @receive_timeout,
        redirect: false,
        retry: false,
        decode_body: false,
        compressed: false,
        into: &cap_body/2
      ] ++ Application.get_env(:crit, :webhook_req_options, [])

    case Req.request(options) do
      {:ok, %Req.Response{status: status}} -> handle_status(job, delivery, status)
      {:error, exception} -> fail(job, delivery, %{last_error: Exception.message(exception)})
    end
  end

  defp handle_status(job, delivery, status) when status in 200..299 do
    {:ok, _} = Webhooks.record_success(delivery, job.attempt, status)
    :ok
  end

  defp handle_status(job, delivery, status) when status in 300..399,
    do: fail(job, delivery, %{last_status_code: status, last_error: "redirect not followed"})

  defp handle_status(job, delivery, status) when status in [408, 429],
    do: fail(job, delivery, %{last_status_code: status, last_error: "HTTP #{status}"})

  defp handle_status(job, delivery, status) when status in 400..499,
    do: cancel(job, delivery, %{last_status_code: status, last_error: "HTTP #{status}"})

  defp handle_status(job, delivery, status),
    do: fail(job, delivery, %{last_status_code: status, last_error: "HTTP #{status}"})

  # Retry, unless this was the last attempt.
  defp fail(job, delivery, attrs) do
    final? = job.attempt >= job.max_attempts
    {:ok, _} = Webhooks.record_failure(delivery, job.attempt, attrs, final?)
    log_failure(delivery, attrs, final?)
    {:error, attrs.last_error}
  end

  # No retry.
  defp cancel(job, delivery, attrs) do
    {:ok, _} = Webhooks.record_failure(delivery, job.attempt, attrs, true)
    log_failure(delivery, attrs, true)
    {:cancel, attrs.last_error}
  end

  # The URL and secret never go into logs.
  defp log_failure(delivery, attrs, final?) do
    Logger.info(
      "[Webhooks] Delivery #{delivery.id} (#{delivery.event}) failed: #{attrs.last_error}" <>
        if(final?, do: ", giving up", else: ", will retry")
    )
  end

  # Connect to the checked address; the hostname goes in Host and SNI.
  defp pinned_url(%{uri: %URI{} = uri, ip: ip}),
    do: URI.to_string(%{uri | host: ip |> :inet.ntoa() |> to_string(), userinfo: nil})

  defp host_header(%{uri: %URI{scheme: scheme, port: port}, host: host}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    if port == URI.default_port(scheme), do: host, else: "#{host}:#{port}"
  end

  # Count the response body and stop reading after 64 KB; nothing is kept.
  defp cap_body({:data, data}, {request, response}) do
    size = Req.Response.get_private(response, :crit_body_size, 0) + byte_size(data)
    response = Req.Response.put_private(response, :crit_body_size, size)

    if size > @max_response_bytes,
      do: {:halt, {request, response}},
      else: {:cont, {request, response}}
  end
end
