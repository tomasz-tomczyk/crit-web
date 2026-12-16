defmodule CritWeb.ServiceAccountApiTest do
  @moduledoc """
  The API as a service account: org isolation, token scopes, ownership
  limits and the `/api/auth` endpoints.
  """
  use CritWeb.ConnCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Repo, Review, Reviews, ServiceAccounts}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1"}]

  setup do
    alice = oauth_user_fixture()
    org_a = organization_fixture(alice)
    carol = oauth_user_fixture()
    org_b = organization_fixture(carol)

    sa = service_account_fixture(org_a, %{"name" => "deploy-bot"})
    {token, _} = service_account_token_fixture(sa)

    %{alice: alice, carol: carol, org_a: org_a, org_b: org_b, sa: sa, token: token}
  end

  # A fresh IP per request: the per-IP limits (writes, unknown-token 404s)
  # are not disabled in tests and 127.0.0.1 is shared by the whole suite.
  defp anon_conn do
    %{build_conn() | remote_ip: {10, :rand.uniform(250), :rand.uniform(250), :rand.uniform(250)}}
  end

  defp bearer(token), do: anon_conn() |> put_req_header("authorization", "Bearer " <> token)

  defp sa_review(sa) do
    {:ok, review} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [], [])
    review
  end

  defp user_review(user, org, visibility \\ :organization) do
    {:ok, review} =
      Reviews.create_review(Scope.for_user(user), @files, 0, [], [],
        org: org.slug,
        visibility: visibility
      )

    review
  end

  describe "org isolation" do
    test "a service account in org A cannot read, list, write or delete org B's reviews", %{
      token: token,
      carol: carol,
      org_b: org_b
    } do
      for visibility <- [:organization, :unlisted, :public] do
        review = user_review(carol, org_b, visibility)

        assert bearer(token)
               |> get(~p"/api/reviews/#{review.token}/document")
               |> json_response(404)

        assert bearer(token)
               |> get(~p"/api/reviews/#{review.token}/comments")
               |> json_response(404)

        assert bearer(token)
               |> get(~p"/api/export/#{review.token}/comments")
               |> json_response(404)

        assert bearer(token) |> get(~p"/api/export/#{review.token}/review") |> response(404)

        # Comments only arrive through the upsert payload.
        conn =
          bearer(token)
          |> put(~p"/api/reviews/#{review.token}", %{
            "delete_token" => review.delete_token,
            "files" => @files,
            "comments" => [%{"body" => "from org A", "start_line" => 1, "end_line" => 1}]
          })

        assert json_response(conn, 404)

        conn = bearer(token) |> delete(~p"/api/reviews", %{"delete_token" => review.delete_token})
        assert json_response(conn, 403)
        assert Repo.get(Review, review.id)
      end
    end

    test "listing never returns another org's reviews", %{
      token: token,
      sa: sa,
      carol: carol,
      org_b: org_b
    } do
      own = sa_review(sa)
      _org_b_review = user_review(carol, org_b, :public)

      body = bearer(token) |> get(~p"/api/reviews") |> json_response(200)
      assert Enum.map(body["reviews"], & &1["token"]) == [own.token]

      conn = bearer(token) |> get(~p"/api/reviews", %{"org" => org_b.slug})
      assert json_response(conn, 403)
    end

    test "creating a review in another org is refused", %{token: token, org_b: org_b} do
      conn = bearer(token) |> post(~p"/api/reviews", %{"files" => @files, "org" => org_b.slug})
      assert json_response(conn, 403)
    end

    test "a review created without an org lands in the service account's org", %{
      token: token,
      sa: sa,
      org_a: org_a
    } do
      conn = bearer(token) |> post(~p"/api/reviews", %{"files" => @files})
      %{"url" => url} = json_response(conn, 201)
      review = Reviews.get_by_token(url |> String.split("/") |> List.last())

      assert review.organization_id == org_a.id
      assert review.service_account_id == sa.id
      assert review.user_id == nil
    end
  end

  # Each endpoint, the scopes it needs, and a request that succeeds with them.
  defp endpoints do
    [
      {"POST /api/reviews", ["reviews:write"], 201,
       fn conn, _review -> post(conn, ~p"/api/reviews", %{"files" => @files}) end},
      {"PUT /api/reviews/:token", ["reviews:write"], 200,
       fn conn, review ->
         put(conn, ~p"/api/reviews/#{review.token}", %{
           "delete_token" => review.delete_token,
           "files" => @files
         })
       end},
      {"DELETE /api/reviews", ["reviews:delete"], 204,
       fn conn, review ->
         delete(conn, ~p"/api/reviews", %{"delete_token" => review.delete_token})
       end},
      {"GET document", ["reviews:read"], 200,
       fn conn, review -> get(conn, ~p"/api/reviews/#{review.token}/document") end},
      {"GET comments", ["comments:read"], 200,
       fn conn, review -> get(conn, ~p"/api/reviews/#{review.token}/comments") end},
      {"GET export review", ["reviews:read", "comments:read"], 200,
       fn conn, review -> get(conn, ~p"/api/export/#{review.token}/review") end},
      {"GET export comments", ["comments:read"], 200,
       fn conn, review -> get(conn, ~p"/api/export/#{review.token}/comments") end},
      {"GET /api/reviews", ["reviews:read"], 200,
       fn conn, _review -> get(conn, ~p"/api/reviews") end}
    ]
  end

  describe "token scopes" do
    test "each scope works on its endpoints and gets 403 elsewhere", %{sa: sa} do
      for token_scope <- all_token_scopes(),
          {name, required, ok_status, request} <- endpoints() do
        {token, _} = service_account_token_fixture(sa, %{scopes: [token_scope]})
        conn = request.(bearer(token), sa_review(sa))

        if required == [token_scope] do
          assert conn.status == ok_status,
                 "#{token_scope} on #{name}: expected #{ok_status}, got #{conn.status}"
        else
          assert conn.status == 403, "#{token_scope} on #{name}: expected 403, got #{conn.status}"
          assert %{"error" => "insufficient_scope"} = Jason.decode!(conn.resp_body)
        end
      end
    end

    test "an endpoint needing two scopes works when the token holds both", %{sa: sa} do
      {token, _} = service_account_token_fixture(sa, %{scopes: ["reviews:read", "comments:read"]})
      review = sa_review(sa)

      assert bearer(token) |> get(~p"/api/export/#{review.token}/review") |> response(200)
    end
  end

  describe "ownership limits" do
    test "another service account in the same org cannot update or delete the review", %{
      sa: sa,
      org_a: org_a
    } do
      review = sa_review(sa)
      {other_token, _} = org_a |> service_account_fixture() |> service_account_token_fixture()

      conn =
        bearer(other_token)
        |> put(~p"/api/reviews/#{review.token}", %{
          "delete_token" => review.delete_token,
          "files" => @files
        })

      assert json_response(conn, 403)

      conn =
        bearer(other_token) |> delete(~p"/api/reviews", %{"delete_token" => review.delete_token})

      assert json_response(conn, 403)
      assert Repo.get(Review, review.id)
    end

    test "a service account cannot update a member's review with its delete_token", %{
      token: token,
      alice: alice,
      org_a: org_a
    } do
      review = user_review(alice, org_a)

      conn =
        bearer(token)
        |> put(~p"/api/reviews/#{review.token}", %{
          "delete_token" => review.delete_token,
          "files" => @files
        })

      assert json_response(conn, 403)
    end

    test "delete_token alone is refused on a service-account review", %{sa: sa, alice: alice} do
      review = sa_review(sa)
      {:ok, {user_token, _}} = Crit.Accounts.create_token(alice, "cli")

      for conn <- [anon_conn(), bearer(user_token)] do
        assert conn
               |> delete(~p"/api/reviews", %{"delete_token" => review.delete_token})
               |> json_response(403)
      end

      update = %{"delete_token" => review.delete_token, "files" => @files}

      # A member who can see the review is refused by the D10 rule.
      assert bearer(user_token)
             |> put(~p"/api/reviews/#{review.token}", update)
             |> json_response(403)

      # An anonymous caller cannot see an org review at all.
      assert anon_conn() |> put(~p"/api/reviews/#{review.token}", update) |> json_response(404)

      assert Repo.get(Review, review.id)
    end

    test "an org member can still read a service-account review", %{sa: sa, alice: alice} do
      review = sa_review(sa)
      {:ok, {user_token, _}} = Crit.Accounts.create_token(alice, "cli")

      assert bearer(user_token)
             |> get(~p"/api/reviews/#{review.token}/document")
             |> json_response(200)
    end
  end

  describe "revocation" do
    test "a revoked token cuts access at once", %{token: token, sa: sa, org_a: org_a} do
      review = sa_review(sa)
      assert bearer(token) |> get(~p"/api/reviews/#{review.token}/document") |> json_response(200)

      {:ok, %{token: record}} = ServiceAccounts.verify_token(token)
      {:ok, _} = ServiceAccounts.revoke_token(org_admin_scope(org_a), record.id)

      conn = bearer(token) |> get(~p"/api/reviews/#{review.token}/document")
      assert %{"error" => "token revoked"} = json_response(conn, 401)
      assert bearer(token) |> get(~p"/api/auth/whoami") |> json_response(401)
    end

    test "a never-expiring token works", %{sa: sa} do
      {token, record} = service_account_token_fixture(sa, %{expires_at: :never})
      assert record.expires_at == nil

      assert %{"type" => "service_account"} =
               bearer(token) |> get(~p"/api/auth/whoami") |> json_response(200)
    end
  end

  describe "/api/auth" do
    test "whoami returns the service account identity, with no id or email", %{
      token: token,
      org_a: org_a
    } do
      body = bearer(token) |> get(~p"/api/auth/whoami") |> json_response(200)

      assert body == %{
               "type" => "service_account",
               "name" => "deploy-bot",
               "org" => %{"name" => org_a.name, "slug" => org_a.slug}
             }
    end

    test "whoami still returns the user for a user token", %{alice: alice} do
      {:ok, {user_token, _}} = Crit.Accounts.create_token(alice, "cli")
      body = bearer(user_token) |> get(~p"/api/auth/whoami") |> json_response(200)

      assert %{"type" => "user", "id" => id, "email" => email} = body
      assert id == alice.id
      assert email == alice.email
    end

    test "orgs returns only the service account's org", %{
      token: token,
      org_a: org_a,
      carol: carol
    } do
      # Even an org with a shared member is not listed.
      membership_fixture(org_a, carol)

      assert [%{"slug" => slug, "role" => "service_account"}] =
               bearer(token) |> get(~p"/api/auth/orgs") |> json_response(200)

      assert slug == org_a.slug
    end

    test "token management is refused and the token keeps working", %{token: token} do
      conn = bearer(token) |> delete(~p"/api/auth/token")
      assert %{"error" => "not_allowed_for_service_accounts"} = json_response(conn, 403)

      assert bearer(token) |> get(~p"/api/auth/whoami") |> json_response(200)
    end
  end
end
