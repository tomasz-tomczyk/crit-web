defmodule Crit.WebhooksEventsTest do
  @moduledoc """
  Which responses queue a `response.submitted` webhook and for whom, the
  transactional outbox, the payload, the signature, the test event and
  redelivery.
  """

  use Crit.DataCase, async: true
  use Oban.Testing, repo: Crit.Repo

  import Crit.AccountsFixtures
  import Ecto.Query
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Repo, Reviews, ServiceAccounts, WebhookDelivery, Webhooks}
  alias Crit.Webhooks.DeliverWorker

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    owner = oauth_user_fixture(%{name: "Owner"})
    org = organization_fixture(owner)
    sa = service_account_fixture(org, %{"name" => "builder"})

    {:ok, sa, secret} =
      ServiceAccounts.update_webhook(org_admin_scope(org), sa, %{
        "webhook_url" => "https://hooks.example.com/crit"
      })

    {:ok, review} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [], [])
    reviewer = Scope.for_user(owner)

    %{owner: owner, org: org, sa: sa, secret: secret, review: review, reviewer: reviewer}
  end

  defp deliveries(sa) do
    Repo.all(
      from d in WebhookDelivery, where: d.service_account_id == ^sa.id, order_by: d.inserted_at
    )
  end

  describe "who gets response.submitted" do
    test "a response on a service account's review goes to that account's webhook", ctx do
      {:ok, response} =
        Reviews.submit_response(ctx.reviewer, ctx.review, %{"state" => "approved"})

      assert [delivery] = deliveries(ctx.sa)
      assert delivery.event == "response.submitted"
      assert delivery.status == :pending
      assert delivery.payload["response"]["id"] == response.id
      assert_enqueued(worker: DeliverWorker, args: %{delivery_id: delivery.id})
    end

    test "Add single comment also sends response.submitted", ctx do
      attrs = %{"start_line" => 1, "end_line" => 1, "body" => "nit", "scope" => "line"}

      {:ok, _comment, response} =
        Reviews.add_single_comment(ctx.reviewer, ctx.review, attrs, file_path: "plan.md")

      assert [delivery] = deliveries(ctx.sa)
      assert delivery.payload["response"]["id"] == response.id
      assert delivery.payload["response"]["state"] == "commented"
    end

    test "the service account's own responses are not sent back to it", ctx do
      {:ok, _} =
        Reviews.submit_response(service_account_scope(ctx.sa), ctx.review, %{
          "state" => "commented",
          "body" => "Summary"
        })

      assert deliveries(ctx.sa) == []
      refute_enqueued(worker: DeliverWorker)
    end

    test "another service account's response goes to the review's creator only", ctx do
      other = service_account_fixture(ctx.org)

      {:ok, other, _} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), other, %{
          "webhook_url" => "https://other.example.com/crit"
        })

      {:ok, _} =
        Reviews.submit_response(service_account_scope(other), ctx.review, %{"state" => "approved"})

      assert [%{payload: %{"response" => %{"author_type" => "service_account"}}}] =
               deliveries(ctx.sa)

      assert deliveries(other) == []
    end

    test "reviews created by people send nothing", ctx do
      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: ctx.org.slug)

      {:ok, _} =
        Reviews.submit_response(service_account_scope(ctx.sa), review, %{"state" => "approved"})

      assert deliveries(ctx.sa) == []
      refute_enqueued(worker: DeliverWorker)
    end

    test "nothing is queued when the account has no webhook", ctx do
      {:ok, _, nil} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), ctx.sa, %{"webhook_url" => ""})

      {:ok, _} = Reviews.submit_response(ctx.reviewer, ctx.review, %{"state" => "approved"})
      assert deliveries(ctx.sa) == []
    end

    test "nothing is queued while the webhook is disabled", ctx do
      ctx.sa
      |> Ecto.Changeset.change(webhook_disabled_at: ~U[2026-01-01 00:00:00Z])
      |> Repo.update!()

      {:ok, _} = Reviews.submit_response(ctx.reviewer, ctx.review, %{"state" => "approved"})
      assert deliveries(ctx.sa) == []
    end
  end

  describe "drafts" do
    test "a draft queues nothing, and the payload never carries comment text", ctx do
      {:ok, _draft} =
        Reviews.create_comment(
          ctx.reviewer,
          ctx.review,
          %{"start_line" => 1, "end_line" => 1, "body" => "draft words only I see"},
          file_path: "plan.md",
          pending: true
        )

      assert deliveries(ctx.sa) == []
      refute_enqueued(worker: DeliverWorker)

      {:ok, _} =
        Reviews.submit_response(ctx.reviewer, ctx.review, %{"state" => "commented"})

      assert [delivery] = deliveries(ctx.sa)
      refute Jason.encode!(delivery.payload) =~ "draft words"
    end
  end

  describe "outbox" do
    test "the delivery and its job roll back with the transaction", ctx do
      {:ok, response} =
        Reviews.submit_response(ctx.reviewer, ctx.review, %{
          "state" => "commented",
          "body" => "Summary"
        })

      Repo.delete_all(WebhookDelivery)
      Repo.delete_all(Oban.Job)

      assert {:error, :abort} =
               Repo.transaction(fn ->
                 {:ok, %WebhookDelivery{}} = Webhooks.enqueue(ctx.review, response)
                 assert [_] = deliveries(ctx.sa)
                 Repo.rollback(:abort)
               end)

      assert deliveries(ctx.sa) == []
      refute_enqueued(worker: DeliverWorker)
    end

    test "a failed response writes no delivery", ctx do
      assert {:error, :invalid_state} =
               Reviews.submit_response(ctx.reviewer, ctx.review, %{"state" => "merged"})

      assert deliveries(ctx.sa) == []
    end
  end

  describe "payload" do
    test "response.submitted has the documented shape", ctx do
      {:ok, response} =
        Reviews.submit_response(ctx.reviewer, ctx.review, %{
          "state" => "changes_requested",
          "body" => "Summary"
        })

      [delivery] = deliveries(ctx.sa)
      base = CritWeb.Endpoint.url()
      token = ctx.review.token

      assert delivery.payload == %{
               "event" => "response.submitted",
               "delivery_id" => delivery.id,
               "occurred_at" =>
                 response.submitted_at |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
               "review" => %{
                 "token" => token,
                 "url" => "#{base}/r/#{token}",
                 "review_round" => ctx.review.review_round
               },
               "response" => %{
                 "id" => response.id,
                 "state" => "changes_requested",
                 "author" => "Owner",
                 "author_type" => "user",
                 "author_is_org_member" => true,
                 "comments_url" => "#{base}/api/reviews/#{token}/comments"
               }
             }
    end

    test "response.author_is_org_member follows the status API rule", ctx do
      outsider = oauth_user_fixture(%{name: "Outsider"})
      member = oauth_user_fixture(%{name: "Member"})
      membership_fixture(ctx.org, member)
      other_sa = service_account_fixture(ctx.org)
      foreign_sa = service_account_fixture(organization_fixture(outsider))

      expected =
        for {scope, want} <- [
              {ctx.reviewer, true},
              {Scope.for_user(member), true},
              {Scope.for_user(outsider), false},
              {service_account_scope(other_sa), true},
              {service_account_scope(foreign_sa), false}
            ],
            into: %{} do
          {:ok, r} = Reviews.submit_response(scope, ctx.review, %{"state" => "approved"})
          {r.id, want}
        end

      sent =
        Map.new(deliveries(ctx.sa), fn d ->
          {d.payload["response"]["id"], d.payload["response"]["author_is_org_member"]}
        end)

      assert sent == expected

      # Same answer as the status API.
      status = Reviews.review_status(Reviews.get_by_token(ctx.review.token))
      for e <- status.responses_in_round, do: assert(sent[e.id] == e.author_is_org_member)
    end

    test "ping has the event, delivery id, time and account name", ctx do
      {:ok, delivery} = Webhooks.send_test_event(org_admin_scope(ctx.org), ctx.sa)

      assert %{
               "event" => "ping",
               "delivery_id" => id,
               "occurred_at" => occurred_at,
               "service_account" => %{"name" => "builder"}
             } = delivery.payload

      assert id == delivery.id
      assert {:ok, _, 0} = DateTime.from_iso8601(occurred_at)
    end
  end

  describe "sign/3" do
    # Expected values computed with:
    #   printf '%s' '<timestamp>.<body>' | openssl dgst -sha256 -hmac '<secret>'
    test "matches fixed vectors" do
      assert Webhooks.sign("whsec_test_secret", 1_700_000_000, ~s({"event":"ping"})) ==
               "sha256=ae2394651d90c0cf67b1a139866a7d93a74295a5750d8d351480bb06145b11f4"

      assert Webhooks.sign(
               "whsec_AAAA",
               1_765_400_000,
               ~s({"delivery_id":"abc","event":"response.submitted"})
             ) ==
               "sha256=b1841ca64a6b893558fd18b0b63aac8590b293fd886dae1e01d6a168c3bda41a"
    end

    test "changes with the timestamp, the body and the secret" do
      sig = Webhooks.sign("s", 1, "{}")
      refute sig == Webhooks.sign("s", 2, "{}")
      refute sig == Webhooks.sign("s", 1, "{ }")
      refute sig == Webhooks.sign("t", 1, "{}")
    end
  end

  describe "send_test_event/2" do
    test "queues a ping delivery", ctx do
      assert {:ok, delivery} = Webhooks.send_test_event(org_admin_scope(ctx.org), ctx.sa)
      assert delivery.event == "ping"
      assert_enqueued(worker: DeliverWorker, args: %{delivery_id: delivery.id})
    end

    test "refuses a plain member and an admin of another org", ctx do
      member = oauth_user_fixture()
      membership = membership_fixture(ctx.org, member, :member)
      member_scope = member |> Scope.for_user() |> Scope.put_organization(ctx.org, membership)

      assert {:error, :unauthorized} = Webhooks.send_test_event(member_scope, ctx.sa)

      other_org = organization_fixture(oauth_user_fixture())

      assert {:error, :unauthorized} =
               Webhooks.send_test_event(org_admin_scope(other_org), ctx.sa)

      assert deliveries(ctx.sa) == []
    end

    test "needs a webhook URL", ctx do
      {:ok, sa, nil} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), ctx.sa, %{"webhook_url" => ""})

      assert {:error, :no_webhook} = Webhooks.send_test_event(org_admin_scope(ctx.org), sa)
    end
  end

  describe "redeliver/3" do
    setup ctx do
      {:ok, delivery} = Webhooks.send_test_event(org_admin_scope(ctx.org), ctx.sa)
      Repo.delete_all(Oban.Job)
      %{delivery: delivery}
    end

    test "requeues a failed delivery with the same id and payload", ctx do
      ctx.delivery
      |> Ecto.Changeset.change(status: :failed, attempts: 8, last_status_code: 500)
      |> Repo.update!()

      assert {:ok, delivery} =
               Webhooks.redeliver(org_admin_scope(ctx.org), ctx.sa, ctx.delivery.id)

      assert delivery.id == ctx.delivery.id
      assert delivery.payload == ctx.delivery.payload
      assert delivery.status == :pending
      assert delivery.attempts == 0
      assert delivery.last_status_code == nil
      assert_enqueued(worker: DeliverWorker, args: %{delivery_id: delivery.id})
    end

    test "requeues a delivered one too", ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :delivered) |> Repo.update!()
      assert {:ok, _} = Webhooks.redeliver(org_admin_scope(ctx.org), ctx.sa, ctx.delivery.id)
    end

    test "refuses a pending delivery whose job can still send it", ctx do
      Oban.insert!(DeliverWorker.new(%{delivery_id: ctx.delivery.id}))

      assert {:error, :in_progress} =
               Webhooks.redeliver(org_admin_scope(ctx.org), ctx.sa, ctx.delivery.id)
    end

    test "requeues a pending delivery with no job left (its last attempt never finished)",
         ctx do
      assert {:ok, delivery} =
               Webhooks.redeliver(org_admin_scope(ctx.org), ctx.sa, ctx.delivery.id)

      assert delivery.status == :pending
      assert_enqueued(worker: DeliverWorker, args: %{delivery_id: delivery.id})
    end

    test "a second click while the first is queued is refused", ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :failed) |> Repo.update!()
      scope = org_admin_scope(ctx.org)

      assert {:ok, _} = Webhooks.redeliver(scope, ctx.sa, ctx.delivery.id)
      assert {:error, :in_progress} = Webhooks.redeliver(scope, ctx.sa, ctx.delivery.id)
      assert length(all_enqueued(worker: DeliverWorker)) == 1
    end

    test "refuses a response delivery while the webhook is disabled; a test event still goes",
         ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :failed) |> Repo.update!()

      sa =
        ctx.sa
        |> Ecto.Changeset.change(webhook_disabled_at: DateTime.utc_now(:second))
        |> Repo.update!()

      assert {:ok, _} = Webhooks.redeliver(org_admin_scope(ctx.org), sa, ctx.delivery.id)

      Repo.delete_all(Oban.Job)

      ctx.delivery
      |> Ecto.Changeset.change(status: :failed, event: "response.submitted")
      |> Repo.update!()

      assert {:error, :disabled} =
               Webhooks.redeliver(org_admin_scope(ctx.org), sa, ctx.delivery.id)
    end

    test "a demoted admin can't redeliver", ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :failed) |> Repo.update!()
      scope = org_admin_scope(ctx.org)

      Repo.update_all(
        from(m in Crit.Organizations.OrganizationMembership,
          where: m.organization_id == ^ctx.org.id
        ),
        set: [role: :member]
      )

      assert {:error, :unauthorized} = Webhooks.redeliver(scope, ctx.sa, ctx.delivery.id)
      assert {:error, :unauthorized} = Webhooks.send_test_event(scope, ctx.sa)
    end
  end

  describe "fail_stuck_deliveries/1" do
    setup ctx do
      {:ok, delivery} = Webhooks.send_test_event(org_admin_scope(ctx.org), ctx.sa)
      two_days_ago = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)

      from(d in WebhookDelivery, where: d.id == ^delivery.id)
      |> Repo.update_all(set: [updated_at: two_days_ago])

      %{delivery: delivery}
    end

    test "fails an old pending delivery with no job left", ctx do
      Repo.delete_all(Oban.Job)

      assert {:ok, 1} = Webhooks.fail_stuck_deliveries()
      assert Repo.get!(WebhookDelivery, ctx.delivery.id).status == :failed
    end

    test "leaves one whose job will still run", ctx do
      assert {:ok, 0} = Webhooks.fail_stuck_deliveries()
      assert Repo.get!(WebhookDelivery, ctx.delivery.id).status == :pending
    end

    test "refuses another account's delivery and unknown ids", ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :failed) |> Repo.update!()
      other = service_account_fixture(ctx.org)

      {:ok, other, _} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), other, %{
          "webhook_url" => "https://other.example.com/crit"
        })

      assert {:error, :not_found} =
               Webhooks.redeliver(org_admin_scope(ctx.org), other, ctx.delivery.id)

      assert {:error, :not_found} =
               Webhooks.redeliver(org_admin_scope(ctx.org), ctx.sa, Ecto.UUID.generate())

      assert {:error, :not_found} = Webhooks.redeliver(org_admin_scope(ctx.org), ctx.sa, "x")
    end

    test "refuses an admin of another org", ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :failed) |> Repo.update!()
      other_org = organization_fixture(oauth_user_fixture())

      assert {:error, :unauthorized} =
               Webhooks.redeliver(org_admin_scope(other_org), ctx.sa, ctx.delivery.id)
    end
  end
end
