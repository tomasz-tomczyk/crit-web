defmodule CritWeb.Org.ServiceAccountsLiveTest do
  use CritWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Repo, Reviews, ServiceAccount, ServiceAccounts, WebhookDelivery}

  @files [%{"path" => "plan.md", "content" => "# Plan\n"}]

  setup %{conn: conn} do
    admin = oauth_user_fixture()
    org = organization_fixture(admin)

    # A suite-wide throttle keys on the client IP; give each test its own.
    conn = %{conn | remote_ip: {10, :rand.uniform(250), :rand.uniform(250), :rand.uniform(250)}}

    %{conn: init_test_session(conn, %{user_id: admin.id}), admin: admin, org: org}
  end

  defp index_path(org), do: ~p"/orgs/#{org.slug}/service-accounts"
  defp show_path(org, sa), do: ~p"/orgs/#{org.slug}/service-accounts/#{sa.id}"

  defp reveal_text(view, selector) do
    view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
  end

  describe "access" do
    test "a plain member is sent back to the members page", %{org: org} do
      member = oauth_user_fixture()
      membership_fixture(org, member, :member)
      conn = init_test_session(build_conn(), %{user_id: member.id})

      assert {:error, {:redirect, %{to: to, flash: %{"error" => "Admin access required."}}}} =
               live(conn, index_path(org))

      assert to == "/orgs/#{org.slug}/members"

      sa = service_account_fixture(org)

      assert {:error, {:redirect, %{to: ^to}}} = live(conn, show_path(org, sa))
    end

    test "a non-member is sent to /orgs", %{org: org} do
      outsider = oauth_user_fixture()
      conn = init_test_session(build_conn(), %{user_id: outsider.id})

      assert {:error, {:redirect, %{to: "/orgs"}}} = live(conn, index_path(org))
    end

    test "another org's service account is not found", %{conn: conn, org: org} do
      other_org = organization_fixture(oauth_user_fixture())
      foreign = service_account_fixture(other_org)

      assert {:error, {:live_redirect, %{to: to, flash: %{"error" => _}}}} =
               live(conn, show_path(org, foreign))

      assert to == index_path(org)
    end

    test "org settings links to the page", %{conn: conn, org: org} do
      {:ok, view, _html} = live(conn, ~p"/orgs/#{org.slug}/settings")

      assert has_element?(view, ~s(a[href="#{index_path(org)}"]))
    end
  end

  describe "creating a service account and a token" do
    test "the admin creates an account, then a token shown once", %{conn: conn, org: org} do
      {:ok, view, _html} = live(conn, index_path(org))
      assert has_element?(view, "#service-accounts-empty")

      view
      |> form("#service-account-form", service_account: %{name: "release-bot"})
      |> render_submit()

      {:ok, [sa]} = ServiceAccounts.list_for_org(org_admin_scope(org))
      assert_patch(view, show_path(org, sa))
      assert has_element?(view, "#service-account-name", "release-bot")

      view
      |> form("#token-form",
        token: %{name: "ci", scopes: ["reviews:read", "reviews:write"], expiry: "90"}
      )
      |> render_submit()

      plaintext = reveal_text(view, "#token-reveal-value") |> String.trim()
      assert "crit_sa_" <> _ = plaintext
      assert {:ok, %{service_account: %{id: sa_id}}} = ServiceAccounts.verify_token(plaintext)
      assert sa_id == sa.id

      {:ok, [token]} = ServiceAccounts.list_tokens(org_admin_scope(org), sa)
      assert token.scopes == ["reviews:read", "reviews:write"]
      assert has_element?(view, "#tokens-list #token-#{token.id}", "ci")

      # Reloading the page never shows the plaintext again.
      {:ok, reloaded, html} = live(conn, show_path(org, sa))
      refute has_element?(reloaded, "#token-reveal")
      refute html =~ plaintext
    end

    test "dismissing the reveal hides the token", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))

      view
      |> form("#token-form", token: %{name: "ci", scopes: ["reviews:read"], expiry: "30"})
      |> render_submit()

      assert has_element?(view, "#token-reveal")
      view |> element("#dismiss-token-reveal") |> render_click()
      refute has_element?(view, "#token-reveal")
    end

    test "a duplicate account name shows an error", %{conn: conn, org: org} do
      service_account_fixture(org, %{"name" => "taken"})
      {:ok, view, _html} = live(conn, index_path(org))

      html =
        view
        |> form("#service-account-form", service_account: %{name: "taken"})
        |> render_submit()

      assert html =~ "is already used in this organization"
    end

    test "a token needs at least one scope", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))

      html =
        view
        |> form("#token-form", token: %{name: "ci", expiry: "90"})
        |> render_submit()

      assert html =~ "pick at least one scope"
      refute has_element?(view, "#token-reveal")
    end

    test "a token that never expires", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))

      view
      |> form("#token-form", token: %{name: "forever", scopes: ["reviews:read"], expiry: "never"})
      |> render_submit()

      {:ok, [token]} = ServiceAccounts.list_tokens(org_admin_scope(org), sa)
      assert token.expires_at == nil
      assert has_element?(view, "#token-#{token.id}", "never expires")
    end

    test "a token with a custom expiry date", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))
      date = Date.utc_today() |> Date.add(45)

      # Picking "custom" shows the date field.
      view |> form("#token-form", token: %{expiry: "custom"}) |> render_change()
      assert has_element?(view, "#token-form input[type=date]")

      view
      |> form("#token-form",
        token: %{
          name: "dated",
          scopes: ["comments:read"],
          expiry: "custom",
          expires_on: Date.to_iso8601(date)
        }
      )
      |> render_submit()

      {:ok, [token]} = ServiceAccounts.list_tokens(org_admin_scope(org), sa)
      assert DateTime.to_date(token.expires_at) == date
    end

    test "a custom expiry in the past is refused", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))
      view |> form("#token-form", token: %{expiry: "custom"}) |> render_change()

      html =
        view
        |> form("#token-form",
          token: %{
            name: "old",
            scopes: ["comments:read"],
            expiry: "custom",
            expires_on: Date.to_iso8601(Date.add(Date.utc_today(), -1))
          }
        )
        |> render_submit()

      assert html =~ "pick a date in the future"
      assert {:ok, []} = ServiceAccounts.list_tokens(org_admin_scope(org), sa)
    end
  end

  describe "token list" do
    test "shows expires-soon, expired and revoked badges and last use", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      now = DateTime.utc_now()

      {_, soon} = service_account_token_fixture(sa, %{name: "soon"})
      soon = set_token_expiry(soon, DateTime.add(now, 3, :day))

      {_, expired} = service_account_token_fixture(sa, %{name: "expired"})
      expired = set_token_expiry(expired, DateTime.add(now, -1, :day))

      {used_plaintext, fine} = service_account_token_fixture(sa, %{name: "fine"})
      {:ok, _} = ServiceAccounts.verify_token(used_plaintext)

      {_, revoked} = service_account_token_fixture(sa, %{name: "gone"})
      {:ok, _} = ServiceAccounts.revoke_token(org_admin_scope(org), revoked.id)

      {:ok, view, _html} = live(conn, show_path(org, sa))

      assert has_element?(view, "#token-#{soon.id} [data-badge=expiring-soon]")
      assert has_element?(view, "#token-#{expired.id} [data-badge=expired]")
      assert has_element?(view, "#token-#{revoked.id} [data-badge=revoked]")
      refute has_element?(view, "#token-#{fine.id} [data-badge]")
      assert has_element?(view, "#token-#{fine.id}", "last used just now")
      assert has_element?(view, "#token-#{soon.id}", "never used")

      # A revoked token has no revoke button.
      refute has_element?(view, "#token-#{revoked.id} button", "Revoke")
    end

    test "the index lists tokens that expire soon", %{conn: conn, org: org} do
      sa = service_account_fixture(org, %{"name" => "nightly"})
      {_, soon} = service_account_token_fixture(sa, %{name: "soon"})
      set_token_expiry(soon, DateTime.add(DateTime.utc_now(), 2, :day))

      {:ok, view, _html} = live(conn, index_path(org))

      assert has_element?(view, "#expiring-tokens #expiring-token-#{soon.id}", "nightly")
    end

    test "revoking a token marks it revoked and the token stops working", %{
      conn: conn,
      org: org
    } do
      sa = service_account_fixture(org)
      {plaintext, token} = service_account_token_fixture(sa)
      {:ok, view, _html} = live(conn, show_path(org, sa))

      view
      |> element("#token-#{token.id} button", "Revoke")
      |> render_click()

      assert has_element?(view, "#token-#{token.id} [data-badge=revoked]")
      assert {:error, :revoked} = ServiceAccounts.verify_token(plaintext)
    end
  end

  describe "webhook" do
    test "saving a URL shows the secret once; it can be rotated", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))
      refute has_element?(view, "#rotate-webhook-secret")

      view
      |> form("#webhook-form", webhook: %{webhook_url: "https://hooks.example.com/crit"})
      |> render_submit()

      first = reveal_text(view, "#webhook-secret-value") |> String.trim()
      assert "whsec_" <> _ = first

      saved = Repo.get!(ServiceAccount, sa.id)
      assert saved.webhook_url == "https://hooks.example.com/crit"
      assert {:ok, ^first} = Crit.Webhooks.decrypt_secret(saved.webhook_secret_encrypted)

      view |> element("#rotate-webhook-secret") |> render_click()
      second = reveal_text(view, "#webhook-secret-value") |> String.trim()
      refute second == first

      {:ok, reloaded, html} = live(conn, show_path(org, sa))
      refute has_element?(reloaded, "#webhook-secret-reveal")
      refute html =~ second
    end

    test "an http URL is refused on the hosted service", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))

      html =
        view
        |> form("#webhook-form", webhook: %{webhook_url: "http://hooks.example.com"})
        |> render_submit()

      assert html =~ "must be an https URL"
      assert Repo.get!(ServiceAccount, sa.id).webhook_url == nil
    end

    test "an auto-disabled webhook shows a banner", %{conn: conn, org: org} do
      sa = service_account_fixture(org)

      {:ok, sa, _} =
        ServiceAccounts.update_webhook(org_admin_scope(org), sa, %{
          "webhook_url" => "https://hooks.example.com"
        })

      sa
      |> Ecto.Changeset.change(
        webhook_disabled_at: DateTime.truncate(DateTime.utc_now(), :second)
      )
      |> Repo.update!()

      {:ok, view, _html} = live(conn, show_path(org, sa))
      assert has_element?(view, "#webhook-disabled-banner", "Webhook disabled")

      # Saving the URL again turns it back on.
      view
      |> form("#webhook-form", webhook: %{webhook_url: "https://hooks.example.com"})
      |> render_submit()

      refute has_element?(view, "#webhook-disabled-banner")
    end

    test "the delivery log shows status, code and attempts", %{conn: conn, org: org} do
      sa = service_account_fixture(org)

      delivered =
        insert_delivery(sa, %{
          status: :delivered,
          attempts: 1,
          last_status_code: 204,
          delivered_at: DateTime.truncate(DateTime.utc_now(), :second)
        })

      failed =
        insert_delivery(sa, %{
          status: :failed,
          attempts: 8,
          last_status_code: 500,
          last_error: "server error"
        })

      {:ok, view, _html} = live(conn, show_path(org, sa))

      refute has_element?(view, "#webhook-deliveries-empty")
      assert has_element?(view, "#delivery-#{delivered.id} [data-status=delivered]")
      assert has_element?(view, "#delivery-#{delivered.id}", "204")
      assert has_element?(view, "#delivery-#{failed.id} [data-status=failed]")
      assert has_element?(view, "#delivery-#{failed.id}", "server error")
      assert has_element?(view, "#delivery-#{failed.id} td", "8")
    end

    test "with no deliveries the log says so", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))

      assert has_element?(view, "#webhook-deliveries-empty")
    end

    test "a URL that resolves to a private address is refused on save", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      host = "internal-#{System.unique_integer([:positive])}.example.com"
      Crit.Webhooks.Resolver.Stub.put(host, [["10.1.2.3"]])
      {:ok, view, _html} = live(conn, show_path(org, sa))

      html =
        view
        |> form("#webhook-form", webhook: %{webhook_url: "https://#{host}/hook"})
        |> render_submit()

      assert html =~ "resolves to a private or reserved address"
      assert Repo.get!(ServiceAccount, sa.id).webhook_url == nil
    end

    test "Send test event queues a ping and shows it in the log", %{conn: conn, org: org} do
      sa = service_account_fixture(org)

      {:ok, sa, _} =
        ServiceAccounts.update_webhook(org_admin_scope(org), sa, %{
          "webhook_url" => "https://hooks.example.com"
        })

      {:ok, view, _html} = live(conn, show_path(org, sa))
      view |> element("#send-test-event") |> render_click()

      assert [delivery] = Repo.all(WebhookDelivery)
      assert delivery.event == "ping"
      assert has_element?(view, "#delivery-#{delivery.id} [data-status=pending]")
      assert has_element?(view, "#flash-info", "Test event queued")
    end

    test "there is no Send test event button without a URL", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, view, _html} = live(conn, show_path(org, sa))
      refute has_element?(view, "#send-test-event")
    end

    test "Redeliver requeues a finished delivery", %{conn: conn, org: org} do
      sa = service_account_fixture(org)

      {:ok, sa, _} =
        ServiceAccounts.update_webhook(org_admin_scope(org), sa, %{
          "webhook_url" => "https://hooks.example.com"
        })

      failed = insert_delivery(sa, %{status: :failed, attempts: 8, last_status_code: 500})
      pending = insert_delivery(sa, %{status: :pending})

      {:ok, view, _html} = live(conn, show_path(org, sa))
      refute has_element?(view, "#redeliver-#{pending.id}")

      view |> element("#redeliver-#{failed.id}") |> render_click()

      assert Repo.get!(WebhookDelivery, failed.id).status == :pending
      assert has_element?(view, "#delivery-#{failed.id} [data-status=pending]")
      assert has_element?(view, "#flash-info", "Delivery queued again")
    end
  end

  describe "reviews" do
    test "lists only this account's reviews in this org", %{conn: conn, org: org} do
      sa = service_account_fixture(org)
      {:ok, own} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [])

      {:ok, by_other_sa} =
        Reviews.create_review(
          service_account_scope(service_account_fixture(org)),
          @files,
          0,
          [],
          []
        )

      other_org = organization_fixture(oauth_user_fixture())

      {:ok, foreign} =
        Reviews.create_review(
          Scope.for_user(org_admin_scope(other_org).user),
          @files,
          0,
          [],
          [],
          org: other_org.slug
        )

      foreign
      |> Ecto.Changeset.change(user_id: nil, service_account_id: sa.id)
      |> Repo.update!()

      {:ok, view, _html} = live(conn, show_path(org, sa))

      assert has_element?(view, ~s(#service-account-reviews a[href="/r/#{own.token}"]))
      refute has_element?(view, ~s(#service-account-reviews a[href="/r/#{by_other_sa.token}"]))
      refute has_element?(view, ~s(#service-account-reviews a[href="/r/#{foreign.token}"]))
    end
  end

  describe "deleting a service account" do
    test "removes it and returns to the list", %{conn: conn, org: org} do
      sa = service_account_fixture(org, %{"name" => "old-bot"})
      {:ok, view, _html} = live(conn, show_path(org, sa))

      view |> element("#delete-service-account") |> render_click()

      assert_patch(view, index_path(org))
      assert has_element?(view, "#service-accounts-empty")
      assert Repo.get(ServiceAccount, sa.id) == nil
    end
  end

  defp insert_delivery(sa, attrs) do
    %WebhookDelivery{service_account_id: sa.id}
    |> WebhookDelivery.create_changeset(%{event: "response.submitted", payload: %{"x" => 1}})
    |> Ecto.Changeset.change(attrs)
    |> Repo.insert!()
  end
end
