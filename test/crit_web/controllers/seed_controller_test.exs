defmodule CritWeb.SeedControllerTest do
  @moduledoc """
  The dev/test seed endpoints for service accounts, responses and webhooks
  (`CritWeb.SeedController`). The Playwright suite and the crit CLI's
  integration tests call them, so their request and response shapes are a
  contract.
  """
  use CritWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Repo, Reviews, ServiceAccount, ServiceAccountToken, WebhookDelivery}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    admin = oauth_user_fixture(%{name: "Admin"})
    org = organization_fixture(admin)
    %{admin: admin, org: org}
  end

  defp post_json(conn, path, body), do: post(conn, path, body)

  defp seed_sa(conn, org, extra \\ %{}) do
    conn
    |> post_json("/api/test/seed-service-account", Map.merge(%{"org_slug" => org.slug}, extra))
    |> json_response(200)
  end

  describe "POST /api/test/seed-service-account" do
    test "creates an account with a working token", %{conn: conn, org: org} do
      body = seed_sa(conn, org, %{"name" => "release", "scopes" => ["reviews:read"]})

      assert %{
               "service_account_id" => sa_id,
               "name" => "release",
               "display_name" => "release[bot]",
               "token" => "crit_sa_" <> _ = token,
               "token_id" => _,
               "scopes" => ["reviews:read"],
               "webhook_secret" => nil
             } = body

      assert {:ok, %{service_account: %ServiceAccount{id: ^sa_id}}} =
               Crit.ServiceAccounts.verify_token(token)
    end

    test "expires: never, a number of days, and a past date", %{conn: conn, org: org} do
      assert %{"expires_at" => nil} = seed_sa(conn, org, %{"expires" => "never"})

      assert %{"expires_at" => soon} = seed_sa(conn, org, %{"expires" => 5})
      {:ok, soon, _} = DateTime.from_iso8601(soon)
      assert DateTime.diff(soon, DateTime.utc_now(), :day) in 4..5

      assert %{"token" => token, "expires_at" => "2020-01-01T00:00:00Z"} =
               seed_sa(conn, org, %{"expires" => "2020-01-01"})

      assert {:error, _} = Crit.ServiceAccounts.verify_token(token)
    end

    test "service_account_id issues another token for that account", %{conn: conn, org: org} do
      %{"service_account_id" => sa_id, "token_id" => first} = seed_sa(conn, org)

      assert %{
               "service_account_id" => ^sa_id,
               "token_id" => second,
               "scopes" => ["comments:read"]
             } =
               seed_sa(conn, org, %{"service_account_id" => sa_id, "scopes" => ["comments:read"]})

      assert second != first

      other_org = organization_fixture(oauth_user_fixture())

      assert conn
             |> post_json("/api/test/seed-service-account", %{
               "org_slug" => other_org.slug,
               "service_account_id" => sa_id
             })
             |> json_response(404)
    end

    test "sets a webhook and returns its secret once", %{conn: conn, org: org} do
      assert %{
               "webhook_url" => "https://hooks.example.com/crit",
               "webhook_secret" => "whsec_" <> _
             } =
               seed_sa(conn, org, %{"webhook_url" => "https://hooks.example.com/crit"})
    end

    test "refuses a webhook URL the SSRF guard refuses", %{conn: conn, org: org} do
      assert %{"error" => "validation_failed", "details" => %{"webhook_url" => [_ | _]}} =
               conn
               |> post_json("/api/test/seed-service-account", %{
                 "org_slug" => org.slug,
                 "webhook_url" => "https://127.0.0.1/hook"
               })
               |> json_response(422)
    end

    test "404 for an unknown org", %{conn: conn} do
      assert %{"error" => "org_not_found"} =
               conn
               |> post_json("/api/test/seed-service-account", %{
                 "org_slug" => "nope-#{System.unique_integer([:positive])}"
               })
               |> json_response(404)
    end
  end

  describe "token state seeds" do
    test "seed-expire-token makes the token expired", %{conn: conn, org: org} do
      %{"token" => token, "token_id" => token_id} = seed_sa(conn, org)

      assert %{"token_id" => ^token_id, "expires_at" => _} =
               conn
               |> post_json("/api/test/seed-expire-token", %{"token_id" => token_id})
               |> json_response(200)

      assert {:error, _} = Crit.ServiceAccounts.verify_token(token)
    end

    test "seed-revoke-token revokes the token", %{conn: conn, org: org} do
      %{"token" => token, "token_id" => token_id} = seed_sa(conn, org)

      assert %{"token_id" => ^token_id, "revoked_at" => revoked_at} =
               conn
               |> post_json("/api/test/seed-revoke-token", %{"token_id" => token_id})
               |> json_response(200)

      assert revoked_at

      assert %ServiceAccountToken{revoked_at: %DateTime{}} =
               Repo.get(ServiceAccountToken, token_id)

      assert {:error, _} = Crit.ServiceAccounts.verify_token(token)
    end

    test "404 for an unknown token", %{conn: conn} do
      assert conn
             |> post_json("/api/test/seed-revoke-token", %{"token_id" => Ecto.UUID.generate()})
             |> json_response(404)
    end
  end

  describe "POST /api/test/seed-org-member" do
    test "adds a member, then changes the role", %{conn: conn, org: org} do
      user = oauth_user_fixture()

      assert %{"role" => "member", "user_id" => user_id} =
               conn
               |> post_json("/api/test/seed-org-member", %{
                 "org_slug" => org.slug,
                 "user_id" => user.id
               })
               |> json_response(200)

      assert user_id == user.id

      assert %{"role" => "admin"} =
               conn
               |> post_json("/api/test/seed-org-member", %{
                 "org_slug" => org.slug,
                 "user_id" => user.id,
                 "role" => "admin"
               })
               |> json_response(200)
    end
  end

  describe "POST /api/reviews/:token/seed-response" do
    setup %{admin: admin} do
      {:ok, review} = Reviews.create_review(Scope.for_user(admin), @files, 0, [], [], [])
      %{review: review}
    end

    test "a user's response publishes their comments", %{conn: conn, review: review} do
      reviewer = oauth_user_fixture(%{name: "Ana"})

      body =
        conn
        |> post_json("/api/reviews/#{review.token}/seed-response", %{
          "user_id" => reviewer.id,
          "state" => "approved",
          "body" => "Ship it",
          "comments" => [%{"body" => "nit", "file" => "plan.md", "start_line" => 3}]
        })
        |> json_response(200)

      assert %{
               "response" => %{
                 "state" => "approved",
                 "body" => "Ship it",
                 "author" => "Ana",
                 "author_type" => "user",
                 "review_round" => round,
                 "comment_ids" => [comment_id]
               },
               "comments" => [%{"id" => comment_id, "body" => "nit", "start_line" => 3}]
             } = body

      assert round == review.review_round
      refute Repo.get!(Crit.Comment, comment_id).pending
    end

    test "pending: true leaves drafts and no response", %{conn: conn, review: review} do
      reviewer = oauth_user_fixture()

      assert %{"response" => nil, "comments" => [%{"id" => id}]} =
               conn
               |> post_json("/api/reviews/#{review.token}/seed-response", %{
                 "user_id" => reviewer.id,
                 "pending" => true,
                 "comments" => [%{"body" => "draft"}]
               })
               |> json_response(200)

      assert Reviews.list_responses(review) == []
      assert Repo.get!(Crit.Comment, id).pending
    end

    test "a service account responds as name[bot]", %{conn: conn, org: org} do
      %{"service_account_id" => sa_id} = seed_sa(conn, org, %{"name" => "triage"})

      # A review another service account of the org created, so the
      # responder is not its creator (D5).
      org_review = org_review(org)

      assert %{"response" => %{"author" => "triage[bot]", "author_type" => "service_account"}} =
               conn
               |> post_json("/api/reviews/#{org_review.token}/seed-response", %{
                 "service_account_id" => sa_id,
                 "state" => "changes_requested",
                 "body" => "Summary"
               })
               |> json_response(200)
    end

    test "review_round moves the response to another round", %{conn: conn, review: review} do
      reviewer = oauth_user_fixture()

      assert %{"response" => %{"review_round" => 7}} =
               conn
               |> post_json("/api/reviews/#{review.token}/seed-response", %{
                 "user_id" => reviewer.id,
                 "body" => "Summary",
                 "review_round" => 7
               })
               |> json_response(200)
    end

    test "the creator may only comment (D5)", %{conn: conn, review: review, admin: admin} do
      assert %{"error" => "state_not_allowed"} =
               conn
               |> post_json("/api/reviews/#{review.token}/seed-response", %{
                 "user_id" => admin.id,
                 "state" => "approved"
               })
               |> json_response(422)
    end

    test "errors: no author, unknown review", %{conn: conn, review: review} do
      assert %{"error" => "author_required"} =
               conn
               |> post_json("/api/reviews/#{review.token}/seed-response", %{})
               |> json_response(422)

      assert conn
             |> post_json("/api/reviews/nope/seed-response", %{"user_id" => Ecto.UUID.generate()})
             |> json_response(404)
    end
  end

  describe "webhook seeds" do
    setup %{conn: conn, org: org} do
      %{"service_account_id" => sa_id} =
        seed_sa(conn, org, %{"webhook_url" => "https://hooks.example.com/crit"})

      %{sa: Repo.get!(ServiceAccount, sa_id)}
    end

    test "seed-webhook-failing-since backdates and clears", %{conn: conn, sa: sa} do
      assert %{"webhook_failing_since" => since} =
               conn
               |> post_json("/api/test/seed-webhook-failing-since", %{
                 "service_account_id" => sa.id,
                 "days_ago" => 3
               })
               |> json_response(200)

      {:ok, since, _} = DateTime.from_iso8601(since)
      assert DateTime.diff(DateTime.utc_now(), since, :day) == 3

      assert %{"webhook_failing_since" => nil} =
               conn
               |> post_json("/api/test/seed-webhook-failing-since", %{
                 "service_account_id" => sa.id,
                 "at" => nil
               })
               |> json_response(200)
    end

    test "webhook-deliveries lists the log, and seed-run-webhook-jobs makes retries due",
         %{conn: conn, sa: sa} do
      {:ok, delivery} =
        Crit.Webhooks.send_test_event(
          org_admin_scope(Repo.preload(sa, :organization).organization),
          sa
        )

      assert %{"deliveries" => [%{"id" => id, "event" => "ping", "status" => "pending"}]} =
               conn
               |> get("/api/test/webhook-deliveries", %{"service_account_id" => sa.id})
               |> json_response(200)

      assert id == delivery.id

      # Put the job where a failed attempt leaves it: retryable, due later.
      {1, _} =
        Repo.update_all(
          from(j in Oban.Job, where: j.queue == "webhooks"),
          set: [
            state: "retryable",
            attempt: 1,
            scheduled_at: DateTime.add(DateTime.utc_now(), 3600, :second)
          ]
        )

      assert %{"jobs" => 1} =
               conn |> post_json("/api/test/seed-run-webhook-jobs", %{}) |> json_response(200)

      assert [%Oban.Job{state: "available"}] = Repo.all(Oban.Job)
      assert %WebhookDelivery{} = Repo.get!(WebhookDelivery, id)
    end

    test "seed-webhook-dns sets stub answers", %{conn: conn} do
      host = "seed-#{System.unique_integer([:positive])}.test"

      assert %{"host" => ^host} =
               conn
               |> post_json("/api/test/seed-webhook-dns", %{
                 "host" => host,
                 "lookups" => [["93.184.216.34"], ["169.254.169.254"]]
               })
               |> json_response(200)

      assert {:ok, [{93, 184, 216, 34}]} = Crit.Webhooks.Resolver.resolve(host)
      assert {:ok, [{169, 254, 169, 254}]} = Crit.Webhooks.Resolver.resolve(host)

      assert conn
             |> post_json("/api/test/seed-webhook-dns", %{"host" => host, "lookups" => []})
             |> json_response(422)
    end
  end

  describe "notification seeds" do
    test "seed-notifications toggles the setting; test-notifications lists batches",
         %{conn: conn, admin: admin} do
      assert %{"enabled" => true, "previous" => false} =
               conn
               |> post_json("/api/test/seed-notifications", %{"enabled" => true})
               |> json_response(200)

      {:ok, review} = Reviews.create_review(Scope.for_user(admin), @files, 0, [], [], [])
      reviewer = oauth_user_fixture()

      %{"comments" => [%{"id" => c1}, %{"id" => c2}]} =
        conn
        |> post_json("/api/reviews/#{review.token}/seed-response", %{
          "user_id" => reviewer.id,
          "comments" => [%{"body" => "one"}, %{"body" => "two"}]
        })
        |> json_response(200)

      assert [%{"recipient_user_id" => recipient, "comment_ids" => ids}] =
               conn
               |> get("/api/reviews/#{review.token}/test-notifications")
               |> json_response(200)

      assert recipient == admin.id
      assert Enum.sort(ids) == Enum.sort([c1, c2])
    end
  end

  defp org_review(org) do
    sa = service_account_fixture(org)
    {:ok, review} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [], [])
    review
  end
end

defmodule CritWeb.SeedControllerConfigTest do
  @moduledoc "seed-webhook-config changes application env: not async."
  use CritWeb.ConnCase, async: false

  test "seed-webhook-config sets allow_private_hosts and returns the old value", %{conn: conn} do
    previous = Crit.Webhooks.URLGuard.allow_private_hosts?()
    on_exit(fn -> Application.put_env(:crit, :webhook_allow_private_hosts, previous) end)

    assert %{"allow_private_hosts" => true, "previous" => ^previous} =
             conn
             |> post("/api/test/seed-webhook-config", %{"allow_private_hosts" => true})
             |> json_response(200)

    assert Crit.Webhooks.URLGuard.allow_private_hosts?()

    assert %{"previous" => true} =
             conn
             |> post("/api/test/seed-webhook-config", %{"allow_private_hosts" => false})
             |> json_response(200)

    refute Crit.Webhooks.URLGuard.allow_private_hosts?()

    assert conn
           |> post("/api/test/seed-webhook-config", %{"allow_private_hosts" => "yes"})
           |> json_response(422)
  end
end
