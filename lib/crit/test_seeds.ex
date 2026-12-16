if Mix.env() in [:test, :dev] do
  defmodule Crit.TestSeeds do
    @moduledoc """
    Data plumbing for the dev/test seed endpoints (`CritWeb.SeedController`),
    used by the Playwright suite and the crit CLI's integration tests.

    Compiled only in `:dev` and `:test`. It reaches past the normal
    authorization rules where a test needs a state that would otherwise take
    days (an expired token, a webhook failing for three days) or a second
    actor (a remote reviewer).
    """

    import Ecto.Query

    alias Crit.Accounts.Scope
    alias Crit.Organizations
    alias Crit.Organizations.{Organization, OrganizationMembership}
    alias Crit.{Repo, Reviews, ServiceAccount, ServiceAccounts, ServiceAccountToken, User}
    alias Crit.WebhookDelivery

    ## Organizations

    @doc "The scope of `org`'s first admin, as the org admin UI would have it."
    def org_admin_scope(%Organization{} = org) do
      membership =
        from(m in OrganizationMembership,
          where: m.organization_id == ^org.id and m.role == :admin,
          order_by: [asc: m.inserted_at],
          limit: 1,
          preload: :user
        )
        |> Repo.one!()

      membership.user
      |> Scope.for_user()
      |> Scope.put_organization(org, membership)
    end

    @doc "Fetches an org by slug. Returns `{:ok, org}` or `{:error, :org_not_found}`."
    def fetch_org(slug) when is_binary(slug) do
      case Organizations.get_organization_by_slug(slug) do
        {:ok, %Organization{} = org} -> {:ok, org}
        _ -> {:error, :org_not_found}
      end
    end

    def fetch_org(_), do: {:error, :org_not_found}

    @doc "Adds (or re-roles) `user_id` in `org` with `role` (`:admin` or `:member`)."
    def put_member(%Organization{} = org, user_id, role) when role in [:admin, :member] do
      case fetch_user(user_id) do
        {:error, _} = error ->
          error

        {:ok, user} ->
          case Organizations.get_membership_for_user(org.id, user.id) do
            {:ok, membership} ->
              membership |> Ecto.Changeset.change(role: role) |> Repo.update()

            _ ->
              Repo.insert(%OrganizationMembership{
                organization_id: org.id,
                user_id: user.id,
                role: role
              })
          end
      end
    end

    ## Service accounts

    @doc """
    Creates a service account in `org` with one token, and an optional
    webhook. `opts`:

      * `:service_account_id`: add the token to this account of `org`
        instead of creating one
      * `:name` (default `agent-<n>`)
      * `:scopes` (default every scope)
      * `:expires`: a number of days, `"never"`, or an ISO 8601 date or
        datetime, which may be in the past (default: the normal default)
      * `:token_name`
      * `:webhook_url`: saved through the SSRF guard, like the admin UI

    Returns `{:ok, %{service_account, token, plaintext, webhook_secret}}`.
    """
    def create_service_account(%Organization{} = org, opts) do
      admin = org_admin_scope(org)
      name = opts[:name] || "agent-#{random_suffix()}"

      with {:ok, expiry} <- parse_expiry(opts[:expires]),
           {:ok, sa} <- existing_or_new(admin, org, opts[:service_account_id], name),
           {:ok, {plaintext, token}} <-
             ServiceAccounts.create_token(admin, sa, %{
               name: opts[:token_name] || "token-#{random_suffix()}",
               scopes: opts[:scopes] || ServiceAccountToken.valid_scopes(),
               expires_at: create_expiry(expiry)
             }),
           {:ok, token} <- apply_expiry(token, expiry),
           {:ok, sa, secret} <- maybe_set_webhook(admin, sa, opts[:webhook_url]) do
        {:ok,
         %{
           service_account: Repo.preload(sa, :organization),
           token: token,
           plaintext: plaintext,
           webhook_secret: secret
         }}
      end
    end

    defp existing_or_new(admin, _org, nil, name),
      do: ServiceAccounts.create(admin, %{"name" => name})

    defp existing_or_new(_admin, org, id, _name) do
      case fetch_service_account(id) do
        {:ok, %ServiceAccount{organization_id: org_id} = sa} when org_id == org.id -> {:ok, sa}
        _ -> {:error, :not_found}
      end
    end

    # Random, not System.unique_integer: the e2e database outlives a server
    # restart.
    defp random_suffix, do: :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)

    # {:create, value} is passed to create_token; {:set, datetime} is written
    # afterwards (create_token refuses past dates).
    defp parse_expiry(nil), do: {:ok, {:create, nil}}
    defp parse_expiry("never"), do: {:ok, {:create, :never}}

    defp parse_expiry(days) when is_integer(days),
      do: {:ok, {:set, DateTime.add(DateTime.utc_now(), days, :day)}}

    defp parse_expiry(value) when is_binary(value) do
      case Integer.parse(value) do
        {days, ""} ->
          parse_expiry(days)

        _ ->
          case DateTime.from_iso8601(value) do
            {:ok, dt, _offset} ->
              {:ok, {:set, dt}}

            _ ->
              case Date.from_iso8601(value) do
                {:ok, date} -> {:ok, {:set, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}}
                _ -> {:error, :invalid_expiry}
              end
          end
      end
    end

    defp parse_expiry(_), do: {:error, :invalid_expiry}

    defp create_expiry({:create, value}), do: value
    defp create_expiry({:set, _}), do: :never

    defp apply_expiry(token, {:create, _}), do: {:ok, token}
    defp apply_expiry(token, {:set, dt}), do: set_token_expiry(token, dt)

    defp maybe_set_webhook(_admin, sa, url) when url in [nil, ""], do: {:ok, sa, nil}

    defp maybe_set_webhook(admin, sa, url) do
      ServiceAccounts.update_webhook(admin, sa, %{"webhook_url" => url})
    end

    @doc "Fetches a token by id."
    def fetch_token(id) do
      with {:ok, uuid} <- Ecto.UUID.cast(id),
           %ServiceAccountToken{} = token <- Repo.get(ServiceAccountToken, uuid) do
        {:ok, Repo.preload(token, service_account: :organization)}
      else
        _ -> {:error, :not_found}
      end
    end

    @doc "Sets a token's `expires_at` (any time, past included)."
    def set_token_expiry(%ServiceAccountToken{} = token, %DateTime{} = expires_at) do
      token
      |> Ecto.Changeset.change(expires_at: DateTime.truncate(expires_at, :second))
      |> Repo.update()
    end

    @doc "Revokes a token as its org's admin would."
    def revoke_token(%ServiceAccountToken{} = token) do
      token = Repo.preload(token, service_account: :organization)
      ServiceAccounts.revoke_token(org_admin_scope(token.service_account.organization), token.id)
    end

    @doc "Fetches a user by id."
    def fetch_user(id) do
      with {:ok, uuid} <- Ecto.UUID.cast(id),
           %User{} = user <- Repo.get(User, uuid) do
        {:ok, user}
      else
        _ -> {:error, :user_not_found}
      end
    end

    @doc "Fetches a service account (organization preloaded) by id."
    def fetch_service_account(id) do
      with {:ok, uuid} <- Ecto.UUID.cast(id),
           %ServiceAccount{} = sa <- Repo.get(ServiceAccount, uuid) do
        {:ok, Repo.preload(sa, :organization)}
      else
        _ -> {:error, :not_found}
      end
    end

    ## Responses

    @doc """
    Acts as a remote reviewer on `review`: `author` is a `%User{}` or a
    `%ServiceAccount{}`. Writes `comments` as drafts, then, unless
    `pending: true`, submits a response with `state` and `body`, which
    publishes them. `review_round` moves the response to another round
    afterwards (to build a history across rounds).

    Returns `{:ok, %{response: response | nil, comments: [comment]}}` or the
    errors of `Reviews.create_comment/4` and `Reviews.submit_response/3`.
    """
    def respond(review, author, opts) do
      scope = author_scope(author)

      with {:ok, comments} <- create_drafts(scope, review, opts[:comments] || []),
           {:ok, response} <- maybe_submit(scope, review, opts) do
        {:ok, %{response: response, comments: comments}}
      end
    end

    defp author_scope(%User{} = user), do: Scope.for_user(user)

    defp author_scope(%ServiceAccount{} = sa),
      do: Scope.for_service_account(sa, ServiceAccountToken.valid_scopes())

    defp create_drafts(scope, review, comments) do
      Enum.reduce_while(comments, {:ok, []}, fn attrs, {:ok, acc} ->
        case Reviews.create_comment(scope, review, comment_attrs(review, attrs), pending: true) do
          {:ok, comment} -> {:cont, {:ok, [comment | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end

    @doc "Comment attrs in the shape `seed-comment` takes (review scope without a file)."
    def comment_attrs(review, params) do
      scope = params["scope"] || if(params["file"], do: "line", else: "review")

      if scope == "review" do
        %{"body" => params["body"] || "web reviewer comment", "scope" => "review"}
      else
        %{
          "start_line" => params["start_line"] || 1,
          "end_line" => params["end_line"] || params["start_line"] || 1,
          "body" => params["body"] || "web reviewer comment",
          "file_path" => params["file"] || hd(review.files).file_path,
          "scope" => scope
        }
      end
    end

    defp maybe_submit(scope, review, opts) do
      if opts[:pending], do: {:ok, nil}, else: submit(scope, review, opts)
    end

    defp submit(scope, review, opts) do
      with {:ok, response} <-
             Reviews.submit_response(scope, review, %{
               "state" => opts[:state] || "commented",
               "body" => opts[:body]
             }) do
        move_round(response, opts[:review_round])
      end
    end

    defp move_round(response, round) when is_integer(round) and round != response.review_round do
      with {:ok, response} <-
             response |> Ecto.Changeset.change(review_round: round) |> Repo.update() do
        {:ok, Repo.preload(response, [:user, :service_account, :comments], force: true)}
      end
    end

    defp move_round(response, _), do: {:ok, response}

    ## Webhooks

    @doc """
    Makes every scheduled or retryable job in the `webhooks` queue available
    now, so a test sees a retry without waiting for the backoff. Returns the
    number of jobs.
    """
    def run_webhook_jobs do
      {:ok, count} =
        Oban.retry_all_jobs(
          from(j in Oban.Job,
            where: j.queue == "webhooks" and j.state in ["scheduled", "retryable"]
          )
        )

      count
    end

    @doc "Sets when the service account's deliveries started failing (nil clears it)."
    def set_webhook_failing_since(%ServiceAccount{} = sa, at) do
      sa
      |> Ecto.Changeset.change(webhook_failing_since: at && DateTime.truncate(at, :second))
      |> Repo.update()
    end

    @doc "The service account's deliveries, newest first."
    def list_deliveries(%ServiceAccount{id: id}) do
      Repo.all(
        from d in WebhookDelivery,
          where: d.service_account_id == ^id,
          order_by: [desc: d.inserted_at, desc: d.id]
      )
    end

    @doc "Sets `WEBHOOK_ALLOW_PRIVATE_HOSTS` at runtime. Returns the previous value."
    def put_allow_private_hosts(value) when is_boolean(value) do
      previous = Crit.Webhooks.URLGuard.allow_private_hosts?()
      Application.put_env(:crit, :webhook_allow_private_hosts, value)
      previous
    end

    @doc "Sets the DNS answers of `host` in the stub resolver."
    def put_dns(host, lookups) do
      Crit.Webhooks.Resolver.Stub.put(host, lookups)
    end

    ## Notifications

    @doc """
    The notification batches recorded for `review`, with their comment ids:
    `[%{recipient_user_id, status, comment_ids}]`.
    """
    def list_notifications(review_id) do
      from(b in Crit.Notifications.NotificationBatch,
        where: b.review_id == ^review_id,
        order_by: [asc: b.inserted_at],
        preload: :items
      )
      |> Repo.all()
      |> Enum.map(fn b ->
        %{
          id: b.id,
          recipient_user_id: b.recipient_user_id,
          status: b.status,
          comment_ids: Enum.map(b.items, & &1.comment_id)
        }
      end)
    end

    @doc "Turns discussion notifications on or off. Returns the previous value."
    def put_notifications_enabled(value) when is_boolean(value) do
      # A direct change: the settings row of a fresh test database fails
      # Setting.changeset's other validations.
      setting = Crit.Settings.get()
      {:ok, _} = setting |> Ecto.Changeset.change(notifications_enabled: value) |> Repo.update()
      setting.notifications_enabled
    end
  end
end
