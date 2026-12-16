defmodule Crit.Webhooks do
  @moduledoc """
  Webhooks for service accounts: the signing secret (generated, encrypted at
  rest), the SSRF guard (`Crit.Webhooks.URLGuard`), queueing events
  (`enqueue/2`, a transactional outbox), signing, and the delivery log.
  `Crit.Webhooks.DeliverWorker` sends them.

  Delivery is at least once and unordered: receivers dedupe by
  `X-Crit-Delivery` and order by `review.review_round` and `occurred_at`.
  """

  import Ecto.Query

  require Logger

  alias Crit.Accounts.Scope
  alias Crit.Repo
  alias Crit.{ServiceAccount, WebhookDelivery}
  alias Crit.Webhooks.{DeliverWorker, URLGuard}

  @retention_days 30
  @secret_prefix "whsec_"
  @key_salt "crit webhook secret encryption"
  @sign_salt "crit webhook secret signing"
  @default_delivery_limit 50
  @response_event "response.submitted"
  @ping_event "ping"
  @disable_after_days 3
  # Failures further apart than this are separate runs: the auto-disable
  # clock starts again. One delivery's retries are at most ~14 h apart.
  @failure_run_gap_seconds 24 * 3600
  # Oban job states in which a delivery's job may still send.
  @incomplete_job_states ~w(available scheduled executing retryable)

  def retention_days, do: @retention_days
  def disable_after_days, do: @disable_after_days

  ## Secrets

  @doc """
  A new random webhook signing secret (`whsec_` + 32 random bytes). Shown to
  the admin once; stored only through `encrypt_secret/1`.
  """
  def generate_secret do
    @secret_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  @doc """
  Encrypts a webhook secret for storage. The key comes from
  `WEBHOOK_ENCRYPTION_KEY`, or from the endpoint's `secret_key_base` when that
  is unset. Changing the key makes stored secrets unreadable, so admins must
  rotate them afterwards.
  """
  def encrypt_secret(plaintext) when is_binary(plaintext) do
    {secret, sign_secret} = keys()
    Plug.Crypto.MessageEncryptor.encrypt(plaintext, secret, sign_secret)
  end

  @doc "Decrypts a stored webhook secret. Returns `{:ok, plaintext}` or `:error`."
  def decrypt_secret(encrypted) when is_binary(encrypted) do
    {secret, sign_secret} = keys()
    Plug.Crypto.MessageEncryptor.decrypt(encrypted, secret, sign_secret)
  end

  def decrypt_secret(_), do: :error

  defp keys do
    base = encryption_key_base()

    {Plug.Crypto.KeyGenerator.generate(base, @key_salt, length: 32),
     Plug.Crypto.KeyGenerator.generate(base, @sign_salt, length: 32)}
  end

  defp encryption_key_base do
    case Application.get_env(:crit, :webhook_encryption_key) do
      key when is_binary(key) and key != "" -> key
      _ -> CritWeb.Endpoint.config(:secret_key_base)
    end
  end

  ## URL validation

  @doc """
  Checks a webhook URL before it is saved. Returns `:ok` or
  `{:error, message}`.

  This is the SSRF guard (`Crit.Webhooks.URLGuard`): the scheme, the shape
  of the host, and every address the host resolves to. Pass
  `resolve: false` to check only the shape (form validation while typing).
  Delivery runs the same guard again before each request.
  """
  def validate_url(url, opts \\ []) do
    case URLGuard.check(url, opts) do
      {:ok, _target} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  ## Events

  @doc """
  Queues the `response.submitted` event for `response` on `review`. Call it
  inside the transaction that inserts the response (transactional outbox):
  the delivery row and its Oban job commit or roll back with the response.

  Recipient: the service account that created the review, when it has a
  webhook URL and the webhook is not disabled. Its own responses are not
  sent back to it (it already knows), and reviews created by people send
  nothing: webhooks belong to service accounts.

  Returns `{:ok, delivery}`, `{:ok, nil}` when nothing is sent, or
  `{:error, reason}`.
  """
  # Map patterns, not %Review{}: Crit.Review compiles after this module.
  def enqueue(%{service_account_id: nil}, %{review_id: _}), do: {:ok, nil}

  def enqueue(%{service_account_id: sa_id}, %{service_account_id: sa_id, review_id: _}),
    do: {:ok, nil}

  def enqueue(%{token: _} = review, %{review_id: _} = response) do
    case Repo.get(ServiceAccount, review.service_account_id) do
      %ServiceAccount{webhook_url: url, webhook_disabled_at: nil} = service_account
      when is_binary(url) ->
        response = Repo.preload(response, [:user, :service_account])

        insert_delivery(service_account, @response_event, fn delivery_id ->
          response_payload(delivery_id, review, response)
        end)

      _ ->
        {:ok, nil}
    end
  end

  @doc """
  Queues a `ping` delivery to the service account's webhook, so an admin can
  check the receiver. Sent even when the webhook is disabled (a disabled
  webhook stays disabled until its URL is saved again). Org admins only.
  """
  def send_test_event(%Scope{} = scope, %ServiceAccount{} = service_account) do
    with :ok <- check_admin(scope, service_account),
         :ok <- check_has_webhook(service_account) do
      Repo.transact(fn ->
        insert_delivery(service_account, @ping_event, fn delivery_id ->
          ping_payload(delivery_id, service_account)
        end)
      end)
    end
  end

  @doc """
  Sends a finished delivery again, with the same payload and
  `X-Crit-Delivery` id (so receivers that dedupe by id see the same event).
  Org admins only. Returns `{:ok, delivery}` or `{:error, reason}` where
  reason is `:unauthorized`, `:not_found`, `:no_webhook`, `:disabled` (a
  `response.submitted` delivery while the webhook is off; a test event still
  goes) or `:in_progress` (a job for it may still send, or another admin
  just queued it).

  A delivery left `pending` with no job that can still send it (its last
  attempt timed out or crashed) can be redelivered.
  """
  def redeliver(%Scope{} = scope, %ServiceAccount{} = service_account, delivery_id) do
    with :ok <- check_admin(scope, service_account),
         :ok <- check_has_webhook(service_account),
         {:ok, delivery} <- fetch_delivery(service_account, delivery_id),
         :ok <- check_enabled_for(service_account, delivery),
         :ok <- check_not_in_flight(delivery) do
      Repo.transact(fn ->
        with :ok <- claim_for_redelivery(delivery),
             {:ok, job} <- Oban.insert(DeliverWorker.new(%{delivery_id: delivery.id})),
             :ok <- if(job.conflict?, do: {:error, :in_progress}, else: :ok) do
          {:ok, Repo.get!(WebhookDelivery, delivery.id)}
        end
      end)
    end
  end

  defp check_enabled_for(%ServiceAccount{webhook_disabled_at: nil}, _delivery), do: :ok
  defp check_enabled_for(_service_account, %WebhookDelivery{event: @ping_event}), do: :ok
  defp check_enabled_for(_service_account, _delivery), do: {:error, :disabled}

  defp check_not_in_flight(%WebhookDelivery{status: :pending, id: id}) do
    if job_in_flight?(id), do: {:error, :in_progress}, else: :ok
  end

  defp check_not_in_flight(_delivery), do: :ok

  defp job_in_flight?(delivery_id) do
    Repo.exists?(from j in delivery_jobs([delivery_id]), where: j.state in @incomplete_job_states)
  end

  defp delivery_jobs(delivery_ids) do
    worker = inspect(DeliverWorker)

    from j in Oban.Job,
      where: j.worker == ^worker and fragment("?->>'delivery_id'", j.args) in ^delivery_ids
  end

  # Flips the row back to pending only if nobody changed it since it was
  # read, so two admins clicking Redeliver queue one send.
  defp claim_for_redelivery(%WebhookDelivery{} = delivery) do
    {count, _} =
      from(d in WebhookDelivery,
        where:
          d.id == ^delivery.id and d.status == ^delivery.status and
            d.updated_at == ^delivery.updated_at
      )
      |> Repo.update_all(
        set: [
          status: :pending,
          attempts: 0,
          last_status_code: nil,
          last_error: nil,
          delivered_at: nil,
          updated_at: now()
        ]
      )

    if count == 1, do: :ok, else: {:error, :in_progress}
  end

  defp fetch_delivery(service_account, delivery_id) do
    with {:ok, id} <- Ecto.UUID.cast(delivery_id),
         %WebhookDelivery{} = delivery <-
           Repo.get_by(WebhookDelivery, id: id, service_account_id: service_account.id) do
      {:ok, delivery}
    else
      _ -> {:error, :not_found}
    end
  end

  defp insert_delivery(service_account, event, build_payload) do
    delivery_id = Ecto.UUID.generate()

    with {:ok, delivery} <-
           %WebhookDelivery{id: delivery_id, service_account_id: service_account.id}
           |> WebhookDelivery.create_changeset(%{
             event: event,
             payload: build_payload.(delivery_id)
           })
           |> Repo.insert(),
         {:ok, _job} <- Oban.insert(DeliverWorker.new(%{delivery_id: delivery_id})) do
      {:ok, delivery}
    end
  end

  ## Payloads

  @doc false
  def response_payload(delivery_id, review, response) do
    serialized = Crit.Reviews.serialize_response(response)

    %{
      "event" => @response_event,
      "delivery_id" => delivery_id,
      "occurred_at" => DateTime.to_iso8601(DateTime.truncate(response.submitted_at, :second)),
      "review" => %{
        "token" => review.token,
        "url" => review_url(review.token),
        "review_round" => review.review_round
      },
      "response" => %{
        "id" => response.id,
        "state" => serialized.state,
        "author" => serialized.author,
        "author_type" => serialized.author_type,
        # Same rule as the status API (`Reviews.author_is_org_member?/2`).
        "author_is_org_member" => Crit.Reviews.author_is_org_member?(review, response),
        "comments_url" => review_url(review.token, "/comments")
      }
    }
  end

  @doc false
  def ping_payload(delivery_id, %ServiceAccount{} = service_account) do
    %{
      "event" => @ping_event,
      "delivery_id" => delivery_id,
      "occurred_at" => DateTime.to_iso8601(now()),
      "service_account" => %{"name" => service_account.name}
    }
  end

  defp review_url(token), do: CritWeb.Endpoint.url() <> "/r/" <> token
  defp review_url(token, suffix), do: CritWeb.Endpoint.url() <> "/api/reviews/" <> token <> suffix

  ## Signing

  @doc """
  The `X-Crit-Signature-256` value: `"sha256=" <> hex(HMAC-SHA256(secret,
  "<timestamp>.<body>"))`. `timestamp` is the `X-Crit-Timestamp` value
  (Unix seconds) and `body` the exact request body bytes.
  """
  def sign(secret, timestamp, body)
      when is_binary(secret) and is_integer(timestamp) and is_binary(body) do
    mac = :crypto.mac(:hmac, :sha256, secret, "#{timestamp}.#{body}")
    "sha256=" <> Base.encode16(mac, case: :lower)
  end

  ## Delivery state (used by DeliverWorker)

  @doc false
  def get_pending_delivery(id) do
    Repo.one(
      from d in WebhookDelivery,
        where: d.id == ^id and d.status == :pending,
        preload: :service_account
    )
  end

  @doc false
  def record_success(%WebhookDelivery{} = delivery, attempt, status_code) do
    {:ok, delivery} =
      delivery
      |> WebhookDelivery.attempt_changeset(%{
        status: :delivered,
        attempts: attempt,
        last_status_code: status_code,
        last_error: nil,
        delivered_at: now()
      })
      |> Repo.update()

    from(sa in ServiceAccount,
      where: sa.id == ^delivery.service_account_id and not is_nil(sa.webhook_failing_since)
    )
    |> Repo.update_all(set: [webhook_failing_since: nil])

    {:ok, delivery}
  end

  @doc """
  Records a failed attempt. `final?` marks the delivery `failed` (no more
  retries); otherwise it stays `pending`. Every failure also feeds the
  auto-disable rule: once the service account's deliveries have failed with
  no success for #{@disable_after_days} days, its webhook is disabled and
  its other pending deliveries are failed.
  """
  def record_failure(%WebhookDelivery{} = delivery, attempt, attrs, final?) do
    # Read before this attempt is written: the previous failed attempt of
    # any delivery of this account, this one included.
    previous_failure_at = last_failure_at(delivery.service_account_id)

    with {:ok, delivery} <- update_attempt(delivery, attempt, attrs, final?) do
      maybe_disable(delivery.service_account_id, previous_failure_at)
      {:ok, delivery}
    end
  end

  @doc """
  Marks a delivery failed without counting it against the webhook: it was
  not sent because the webhook is off or has no URL.
  """
  def record_skipped(%WebhookDelivery{} = delivery, attempt, reason) do
    update_attempt(delivery, attempt, %{last_error: reason}, true)
  end

  defp update_attempt(delivery, attempt, attrs, final?) do
    delivery
    |> WebhookDelivery.attempt_changeset(
      Map.merge(attrs, %{status: if(final?, do: :failed, else: :pending), attempts: attempt})
    )
    |> Repo.update()
  end

  defp last_failure_at(service_account_id) do
    Repo.one(
      from d in WebhookDelivery,
        where: d.service_account_id == ^service_account_id and not is_nil(d.last_error),
        select: max(d.updated_at)
    )
  end

  # Only a continuous run of failures turns the webhook off: a failure more
  # than a day after the previous one starts the clock again, so one
  # transient error long after an old outage doesn't disable it.
  defp maybe_disable(service_account_id, previous_failure_at) do
    now = now()

    restart? =
      is_nil(previous_failure_at) or
        DateTime.diff(now, previous_failure_at) > @failure_run_gap_seconds

    query =
      if restart?,
        do:
          from(sa in ServiceAccount,
            where: sa.id == ^service_account_id,
            select: sa.webhook_failing_since,
            update: [set: [webhook_failing_since: ^now]]
          ),
        else:
          from(sa in ServiceAccount,
            where: sa.id == ^service_account_id,
            select: sa.webhook_failing_since,
            update: [set: [webhook_failing_since: coalesce(sa.webhook_failing_since, ^now)]]
          )

    case Repo.update_all(query, []) do
      {1, [failing_since]} ->
        if DateTime.diff(now, failing_since, :day) >= @disable_after_days,
          do: disable(service_account_id, now)

      # The service account is gone.
      _ ->
        :ok
    end

    :ok
  end

  defp disable(service_account_id, now) do
    {count, _} =
      from(sa in ServiceAccount,
        where: sa.id == ^service_account_id and is_nil(sa.webhook_disabled_at)
      )
      |> Repo.update_all(set: [webhook_disabled_at: now])

    if count == 1 do
      Logger.warning(
        "[Webhooks] Disabled the webhook of service account #{service_account_id} " <>
          "after #{@disable_after_days} days of failed deliveries"
      )

      {_, pending_ids} =
        from(d in WebhookDelivery,
          where: d.service_account_id == ^service_account_id and d.status == :pending,
          select: d.id
        )
        |> Repo.update_all(
          set: [status: :failed, last_error: "webhook disabled", updated_at: now]
        )

      # Their retries would otherwise wait hours and block a redeliver
      # (the job is unique per delivery while it can still run).
      if pending_ids != [] do
        Oban.cancel_all_jobs(
          from j in delivery_jobs(pending_ids), where: j.state in @incomplete_job_states
        )
      end
    end
  end

  defp check_admin(scope, %ServiceAccount{organization_id: org_id}) do
    if org_id == Scope.org_id(scope) and Crit.Organizations.admin_now?(scope),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp check_has_webhook(%ServiceAccount{webhook_url: url}) when is_binary(url), do: :ok
  defp check_has_webhook(_), do: {:error, :no_webhook}

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  ## Delivery log

  @doc """
  The latest deliveries of `service_account`, newest first. Org admins of its
  org only. Options: `:limit` (default #{@default_delivery_limit}).
  """
  def list_deliveries(%Scope{} = scope, %ServiceAccount{} = service_account, opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_delivery_limit)

    if service_account.organization_id == Scope.org_id(scope) and
         Crit.Organizations.admin_now?(scope) do
      deliveries =
        from(d in WebhookDelivery,
          where: d.service_account_id == ^service_account.id,
          order_by: [desc: d.inserted_at, desc: d.id],
          limit: ^limit
        )
        |> Repo.all()

      {:ok, deliveries}
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Fails deliveries stuck in `pending` for more than `hours` with no job
  left that can send them (the last attempt timed out or the node went
  down mid-send). Run daily by `Crit.Webhooks.CleanupWorker`, so every
  delivery ends `delivered` or `failed`. Returns `{:ok, count}`.
  """
  def fail_stuck_deliveries(hours \\ 24) when is_integer(hours) and hours > 0 do
    cutoff = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> DateTime.truncate(:second)
    worker = inspect(DeliverWorker)

    live_job =
      from j in Oban.Job,
        where:
          j.worker == ^worker and j.state in @incomplete_job_states and
            fragment("?->>'delivery_id'", j.args) == type(parent_as(:delivery).id, :string)

    {count, _} =
      from(d in WebhookDelivery,
        as: :delivery,
        where: d.status == :pending and d.updated_at < ^cutoff,
        where: not exists(live_job)
      )
      |> Repo.update_all(
        set: [
          status: :failed,
          last_error: "no result: the last attempt did not finish",
          updated_at: now()
        ]
      )

    {:ok, count}
  end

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
