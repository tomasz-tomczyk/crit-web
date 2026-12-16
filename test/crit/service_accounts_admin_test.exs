defmodule Crit.ServiceAccountsAdminTest do
  @moduledoc """
  The admin-UI side of `Crit.ServiceAccounts`: webhook URL and secret,
  deleting, listing tokens and reviews, token status.
  """

  use Crit.DataCase, async: true

  import Ecto.Query
  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Repo, Review, ServiceAccount, ServiceAccounts, Webhooks}

  @files [%{"path" => "a.md", "content" => "# A\n"}]

  setup do
    admin = oauth_user_fixture()
    org = organization_fixture(admin)
    sa = service_account_fixture(org)
    %{admin: admin, org: org, sa: sa, scope: org_admin_scope(org)}
  end

  defp member_scope(org) do
    member = oauth_user_fixture()
    membership_fixture(org, member, :member)
    org_scope(member, org)
  end

  describe "update_webhook/3" do
    test "setting a URL the first time generates a secret, stored encrypted", %{
      scope: scope,
      sa: sa
    } do
      assert {:ok, updated, secret} =
               ServiceAccounts.update_webhook(scope, sa, %{
                 "webhook_url" => "https://hooks.example.com/crit"
               })

      assert updated.webhook_url == "https://hooks.example.com/crit"
      assert "whsec_" <> _ = secret
      refute updated.webhook_secret_encrypted == secret
      assert {:ok, ^secret} = Webhooks.decrypt_secret(updated.webhook_secret_encrypted)
    end

    test "changing the URL keeps the secret and returns none", %{scope: scope, sa: sa} do
      {:ok, sa, secret} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      assert {:ok, updated, nil} =
               ServiceAccounts.update_webhook(scope, sa, %{
                 "webhook_url" => "https://b.example.com"
               })

      assert {:ok, ^secret} = Webhooks.decrypt_secret(updated.webhook_secret_encrypted)
    end

    test "saving the URL again turns an auto-disabled webhook back on", %{scope: scope, sa: sa} do
      {:ok, sa, _} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      sa = sa |> Ecto.Changeset.change(webhook_disabled_at: now()) |> Repo.update!()

      assert {:ok, updated, nil} =
               ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => sa.webhook_url})

      assert updated.webhook_disabled_at == nil
    end

    test "a blank URL removes the webhook and its secret", %{scope: scope, sa: sa} do
      {:ok, sa, _} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      assert {:ok, updated, nil} =
               ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "  "})

      assert updated.webhook_url == nil
      assert updated.webhook_secret_encrypted == nil
    end

    test "rejects an http URL on the hosted service", %{scope: scope, sa: sa} do
      assert {:error, changeset} =
               ServiceAccounts.update_webhook(scope, sa, %{
                 "webhook_url" => "http://a.example.com"
               })

      assert "must be an https URL" in errors_on(changeset).webhook_url
    end

    test "refuses a plain member", %{org: org, sa: sa} do
      assert {:error, :unauthorized} =
               ServiceAccounts.update_webhook(member_scope(org), sa, %{
                 "webhook_url" => "https://a.example.com"
               })
    end

    test "refuses an admin of another org", %{sa: sa} do
      other = organization_fixture(oauth_user_fixture())

      assert {:error, :unauthorized} =
               ServiceAccounts.update_webhook(org_admin_scope(other), sa, %{
                 "webhook_url" => "https://a.example.com"
               })
    end
  end

  describe "update_webhook/3 with a stale copy of the account" do
    test "saving re-enables a webhook disabled after the page loaded", %{scope: scope, sa: sa} do
      {:ok, page_copy, _} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      # Turned off in the background; the page still holds the old copy.
      Repo.update_all(from(s in ServiceAccount, where: s.id == ^sa.id),
        set: [webhook_disabled_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )

      assert {:ok, updated, nil} =
               ServiceAccounts.update_webhook(scope, page_copy, %{
                 "webhook_url" => "https://b.example.com"
               })

      assert updated.webhook_disabled_at == nil
      assert Repo.get!(ServiceAccount, sa.id).webhook_disabled_at == nil
    end

    test "keeps a secret another admin set after the page loaded", %{scope: scope, sa: sa} do
      # Both admins loaded the page before any URL was set.
      {:ok, _, first_secret} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      assert {:ok, updated, nil} =
               ServiceAccounts.update_webhook(scope, sa, %{
                 "webhook_url" => "https://b.example.com"
               })

      assert {:ok, ^first_secret} = Webhooks.decrypt_secret(updated.webhook_secret_encrypted)
    end

    test "rotating works on the stored row", %{scope: scope, sa: sa} do
      {:ok, _, _} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      # `sa` predates the URL, but the stored row has one.
      assert {:ok, updated, new} = ServiceAccounts.rotate_webhook_secret(scope, sa)
      assert {:ok, ^new} = Webhooks.decrypt_secret(updated.webhook_secret_encrypted)
    end
  end

  describe "revoke_token/3" do
    test "refuses a token of another service account of the org", %{
      org: org,
      scope: scope,
      sa: sa
    } do
      other = service_account_fixture(org)
      {plaintext, token} = service_account_token_fixture(other)

      assert {:error, :not_found} = ServiceAccounts.revoke_token(scope, sa, token.id)
      assert {:ok, _} = ServiceAccounts.verify_token(plaintext)
    end

    test "revokes a token of the given account", %{scope: scope, sa: sa} do
      {plaintext, token} = service_account_token_fixture(sa)

      assert {:ok, _} = ServiceAccounts.revoke_token(scope, sa, token.id)
      assert {:error, :revoked} = ServiceAccounts.verify_token(plaintext)
    end
  end

  describe "rotate_webhook_secret/2" do
    test "replaces the secret", %{scope: scope, sa: sa} do
      {:ok, sa, old} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      assert {:ok, updated, new} = ServiceAccounts.rotate_webhook_secret(scope, sa)
      refute new == old
      assert {:ok, ^new} = Webhooks.decrypt_secret(updated.webhook_secret_encrypted)
    end

    test "needs a webhook URL first", %{scope: scope, sa: sa} do
      assert {:error, :no_webhook} = ServiceAccounts.rotate_webhook_secret(scope, sa)
    end

    test "refuses a plain member", %{org: org, scope: scope, sa: sa} do
      {:ok, sa, _} =
        ServiceAccounts.update_webhook(scope, sa, %{"webhook_url" => "https://a.example.com"})

      assert {:error, :unauthorized} =
               ServiceAccounts.rotate_webhook_secret(member_scope(org), sa)
    end
  end

  describe "delete/2 and drafts" do
    test "deletes the account's drafts and keeps its published comments", %{scope: scope, sa: sa} do
      sa_scope = service_account_scope(Repo.preload(sa, :organization))
      {:ok, review} = Crit.Reviews.create_review(sa_scope, @files, 0, [], [])
      review = Crit.Reviews.get_by_token(review.token)
      attrs = %{"start_line" => 1, "end_line" => 1, "body" => "x", "scope" => "line"}

      {:ok, draft} =
        Crit.Reviews.create_comment(sa_scope, review, attrs, file_path: "a.md", pending: true)

      {:ok, published} = Crit.Reviews.create_comment(sa_scope, review, attrs, file_path: "a.md")

      assert {:ok, _} = ServiceAccounts.delete(scope, sa)
      refute Repo.get(Crit.Comment, draft.id)
      assert %{service_account_id: nil} = Repo.get(Crit.Comment, published.id)
    end
  end

  describe "delete/2" do
    test "deletes the account and its tokens; its reviews stay without it", %{
      scope: scope,
      sa: sa
    } do
      {plaintext, _token} = service_account_token_fixture(sa)
      {:ok, review} = Crit.Reviews.create_review(service_account_scope(sa), @files, 0, [], [])

      assert {:ok, _} = ServiceAccounts.delete(scope, sa)

      assert Repo.get(ServiceAccount, sa.id) == nil
      assert {:error, :invalid} = ServiceAccounts.verify_token(plaintext)
      assert %Review{service_account_id: nil} = Repo.get(Review, review.id)
    end

    test "refuses a plain member and admins of other orgs", %{org: org, sa: sa} do
      other = organization_fixture(oauth_user_fixture())

      assert {:error, :unauthorized} = ServiceAccounts.delete(member_scope(org), sa)
      assert {:error, :unauthorized} = ServiceAccounts.delete(org_admin_scope(other), sa)
      assert Repo.get(ServiceAccount, sa.id)
    end
  end

  describe "list_tokens/2" do
    test "lists every token of the account, revoked ones included", %{scope: scope, sa: sa} do
      {_, kept} = service_account_token_fixture(sa)
      {_, revoked} = service_account_token_fixture(sa)
      {:ok, _} = ServiceAccounts.revoke_token(scope, revoked.id)
      _other = service_account_token_fixture(service_account_fixture(sa.organization))

      assert {:ok, tokens} = ServiceAccounts.list_tokens(scope, sa)
      assert tokens |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([kept.id, revoked.id])
    end

    test "refuses a plain member", %{org: org, sa: sa} do
      assert {:error, :unauthorized} = ServiceAccounts.list_tokens(member_scope(org), sa)
    end
  end

  describe "list_reviews/3" do
    test "lists only this account's reviews in its own org", %{org: org, scope: scope, sa: sa} do
      {:ok, own} = Crit.Reviews.create_review(service_account_scope(sa), @files, 0, [], [])

      {:ok, _by_other_sa} =
        Crit.Reviews.create_review(
          service_account_scope(service_account_fixture(org)),
          @files,
          0,
          [],
          [],
          []
        )

      # A row in another org that points at this account must not show up.
      other_org = organization_fixture(oauth_user_fixture())
      other_admin = org_admin_scope(other_org)

      {:ok, foreign} =
        Crit.Reviews.create_review(Scope.for_user(other_admin.user), @files, 0, [], [],
          org: other_org.slug
        )

      foreign
      |> Ecto.Changeset.change(user_id: nil, service_account_id: sa.id)
      |> Repo.update!()

      assert {:ok, {[listed], 1}} = ServiceAccounts.list_reviews(scope, sa)
      assert listed.id == own.id
    end

    test "refuses a plain member", %{org: org, sa: sa} do
      assert {:error, :unauthorized} = ServiceAccounts.list_reviews(member_scope(org), sa)
    end
  end

  describe "token_status/2" do
    setup %{sa: sa} do
      {_, token} = service_account_token_fixture(sa)
      %{token: token, now: now()}
    end

    test "an unrevoked token with a far expiry is active", %{token: token, now: now} do
      token = %{token | expires_at: DateTime.add(now, 30, :day)}
      assert ServiceAccounts.token_status(token, now) == :active
    end

    test "a token that never expires is active", %{token: token, now: now} do
      assert ServiceAccounts.token_status(%{token | expires_at: nil}, now) == :active
    end

    test "within 14 days it expires soon", %{token: token, now: now} do
      token = %{token | expires_at: DateTime.add(now, 14, :day)}
      assert ServiceAccounts.token_status(token, now) == :expiring_soon
    end

    test "past its expiry it is expired", %{token: token, now: now} do
      token = %{token | expires_at: DateTime.add(now, -1, :second)}
      assert ServiceAccounts.token_status(token, now) == :expired
    end

    test "revoked wins over everything", %{token: token, now: now} do
      token = %{token | revoked_at: now, expires_at: nil}
      assert ServiceAccounts.token_status(token, now) == :revoked
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
