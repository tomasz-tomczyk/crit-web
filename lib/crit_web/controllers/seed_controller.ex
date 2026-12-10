if Mix.env() in [:test, :dev] do
  defmodule CritWeb.SeedController do
    @moduledoc """
    Dev/test-only endpoints for service accounts, responses and webhooks,
    used by the Playwright suite (`e2e/`) and the crit CLI's integration
    tests. The router mounts them only when `Mix.env() in [:test, :dev]`, and
    this module is not compiled in `:prod`.

    Shapes are listed in the repo CLAUDE.md ("Test/dev seeding").
    """

    use CritWeb, :controller

    alias Crit.{Reviews, TestSeeds}

    ## Organizations

    # POST /api/test/seed-org-member {org_slug, user_id, role?: "member"|"admin"}
    def org_member(conn, %{"org_slug" => slug, "user_id" => user_id} = params) do
      role = if params["role"] == "admin", do: :admin, else: :member

      with {:ok, org} <- TestSeeds.fetch_org(slug),
           {:ok, membership} <- TestSeeds.put_member(org, user_id, role) do
        json(conn, %{
          organization_id: org.id,
          org_slug: org.slug,
          user_id: membership.user_id,
          role: membership.role
        })
      else
        error -> error_json(conn, error)
      end
    end

    ## Service accounts

    # POST /api/test/seed-service-account
    #   {org_slug, service_account_id?, name?, scopes?,
    #    expires?: days | "never" | ISO date/datetime, token_name?, webhook_url?}
    # With service_account_id, issues another token for that account.
    def service_account(conn, %{"org_slug" => slug} = params) do
      opts = [
        service_account_id: params["service_account_id"],
        name: params["name"],
        scopes: params["scopes"],
        expires: params["expires"],
        token_name: params["token_name"],
        webhook_url: params["webhook_url"]
      ]

      with {:ok, org} <- TestSeeds.fetch_org(slug),
           {:ok, seeded} <- TestSeeds.create_service_account(org, opts) do
        sa = seeded.service_account

        json(conn, %{
          service_account_id: sa.id,
          name: sa.name,
          display_name: sa.name <> Crit.DisplayName.bot_suffix(),
          org_slug: org.slug,
          token: seeded.plaintext,
          token_id: seeded.token.id,
          scopes: seeded.token.scopes,
          expires_at: seeded.token.expires_at,
          webhook_url: sa.webhook_url,
          webhook_secret: seeded.webhook_secret
        })
      else
        error -> error_json(conn, error)
      end
    end

    # POST /api/test/seed-expire-token {token_id, expires_at?: ISO datetime}
    # Default: one minute ago.
    def expire_token(conn, %{"token_id" => token_id} = params) do
      at =
        case params["expires_at"] && DateTime.from_iso8601(params["expires_at"]) do
          {:ok, dt, _} -> dt
          _ -> DateTime.add(DateTime.utc_now(), -60, :second)
        end

      with {:ok, token} <- TestSeeds.fetch_token(token_id),
           {:ok, token} <- TestSeeds.set_token_expiry(token, at) do
        json(conn, %{token_id: token.id, expires_at: token.expires_at})
      else
        error -> error_json(conn, error)
      end
    end

    # POST /api/test/seed-revoke-token {token_id}
    def revoke_token(conn, %{"token_id" => token_id}) do
      with {:ok, token} <- TestSeeds.fetch_token(token_id),
           {:ok, token} <- TestSeeds.revoke_token(token) do
        json(conn, %{token_id: token.id, revoked_at: token.revoked_at})
      else
        error -> error_json(conn, error)
      end
    end

    ## Responses

    # POST /api/reviews/:token/seed-response
    #   {user_id | service_account_id, state?: "commented", body?,
    #    comments?: [{body, file?, start_line?, end_line?, scope?}],
    #    pending?: false, review_round?}
    def response(conn, %{"token" => token} = params) do
      with %{} = review <- Reviews.get_by_token(token) || {:error, :not_found},
           {:ok, author} <- fetch_author(params),
           {:ok, result} <-
             TestSeeds.respond(review, author,
               comments: List.wrap(params["comments"]),
               pending: params["pending"] == true,
               state: params["state"],
               body: params["body"],
               review_round: params["review_round"]
             ) do
        json(conn, %{
          response: result.response && Reviews.serialize_response(result.response),
          comments: Enum.map(result.comments, &Reviews.serialize_comment/1)
        })
      else
        error -> error_json(conn, error)
      end
    end

    defp fetch_author(%{"service_account_id" => id}) when is_binary(id),
      do: TestSeeds.fetch_service_account(id)

    defp fetch_author(%{"user_id" => id}) when is_binary(id), do: TestSeeds.fetch_user(id)

    defp fetch_author(_), do: {:error, :author_required}

    ## Webhooks

    # POST /api/test/seed-run-webhook-jobs → {jobs}
    def run_webhook_jobs(conn, _params) do
      json(conn, %{jobs: TestSeeds.run_webhook_jobs()})
    end

    # POST /api/test/seed-webhook-failing-since
    #   {service_account_id, days_ago?: 3 | at?: ISO datetime | at: null}
    def webhook_failing_since(conn, %{"service_account_id" => id} = params) do
      at =
        cond do
          Map.has_key?(params, "days_ago") ->
            DateTime.add(DateTime.utc_now(), -params["days_ago"] * 86_400, :second)

          is_binary(params["at"]) ->
            case DateTime.from_iso8601(params["at"]) do
              {:ok, dt, _} -> dt
              _ -> nil
            end

          true ->
            nil
        end

      with {:ok, sa} <- TestSeeds.fetch_service_account(id),
           {:ok, sa} <- TestSeeds.set_webhook_failing_since(sa, at) do
        json(conn, %{service_account_id: sa.id, webhook_failing_since: sa.webhook_failing_since})
      else
        error -> error_json(conn, error)
      end
    end

    # POST /api/test/seed-webhook-dns {host, lookups: [["ip", ...], ...]}
    # Each lookup answers one resolve; the last one repeats.
    def webhook_dns(conn, %{"host" => host, "lookups" => [_ | _] = lookups})
        when is_binary(host) do
      if Enum.all?(lookups, &(is_list(&1) and Enum.all?(&1, fn ip -> is_binary(ip) end))) do
        TestSeeds.put_dns(host, lookups)
        json(conn, %{host: host, lookups: lookups})
      else
        error_json(conn, {:error, :invalid_lookups})
      end
    end

    def webhook_dns(conn, _params), do: error_json(conn, {:error, :invalid_lookups})

    # POST /api/test/seed-webhook-config {allow_private_hosts: bool}
    # → {allow_private_hosts, previous}. Server-wide: restore it afterwards.
    def webhook_config(conn, %{"allow_private_hosts" => value}) when is_boolean(value) do
      previous = TestSeeds.put_allow_private_hosts(value)
      json(conn, %{allow_private_hosts: value, previous: previous})
    end

    def webhook_config(conn, _params), do: error_json(conn, {:error, :invalid_config})

    # GET /api/test/webhook-deliveries?service_account_id=… → newest first
    def webhook_deliveries(conn, %{"service_account_id" => id}) do
      case TestSeeds.fetch_service_account(id) do
        {:ok, sa} ->
          json(conn, %{
            webhook_disabled_at: sa.webhook_disabled_at,
            webhook_failing_since: sa.webhook_failing_since,
            deliveries:
              Enum.map(TestSeeds.list_deliveries(sa), fn d ->
                Map.take(d, [
                  :id,
                  :event,
                  :status,
                  :attempts,
                  :last_status_code,
                  :last_error,
                  :delivered_at,
                  :payload,
                  :inserted_at
                ])
              end)
          })

        error ->
          error_json(conn, error)
      end
    end

    ## Notifications

    # POST /api/test/seed-notifications {enabled: bool} → {enabled, previous}
    def notifications_enabled(conn, %{"enabled" => value}) when is_boolean(value) do
      previous = TestSeeds.put_notifications_enabled(value)
      json(conn, %{enabled: value, previous: previous})
    end

    # GET /api/reviews/:token/test-notifications
    #   → [{id, recipient_user_id, status, comment_ids}]
    def review_notifications(conn, %{"token" => token}) do
      case Reviews.get_by_token(token) do
        nil -> error_json(conn, {:error, :not_found})
        review -> json(conn, TestSeeds.list_notifications(review.id))
      end
    end

    ## Errors

    defp error_json(conn, {:error, %Ecto.Changeset{} = changeset}) do
      errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
      conn |> put_status(422) |> json(%{error: "validation_failed", details: errors})
    end

    defp error_json(conn, {:error, reason})
         when reason in [:not_found, :org_not_found, :user_not_found] do
      conn |> put_status(404) |> json(%{error: Atom.to_string(reason)})
    end

    defp error_json(conn, {:error, reason}) when is_atom(reason) do
      conn |> put_status(422) |> json(%{error: Atom.to_string(reason)})
    end

    defp error_json(conn, {:error, reason}) when is_binary(reason) do
      conn |> put_status(422) |> json(%{error: reason})
    end
  end
end
