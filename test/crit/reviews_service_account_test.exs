defmodule Crit.ReviewsServiceAccountTest do
  use Crit.DataCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ReviewsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Repo, Review, Reviews}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    alice = oauth_user_fixture()
    org_a = organization_fixture(alice)
    carol = oauth_user_fixture()
    org_b = organization_fixture(carol)

    sa = service_account_fixture(org_a)
    other_sa = service_account_fixture(org_a)
    sa_b = service_account_fixture(org_b)

    %{
      alice: alice,
      carol: carol,
      org_a: org_a,
      org_b: org_b,
      scope: service_account_scope(sa),
      other_scope: service_account_scope(other_sa),
      scope_b: service_account_scope(sa_b)
    }
  end

  defp sa_review(scope, opts \\ []) do
    {:ok, review} = Reviews.create_review(scope, @files, 0, [], [], opts)
    review
  end

  defp org_review(user, org, visibility) do
    {:ok, review} =
      Reviews.create_review(Scope.for_user(user), @files, 0, [], [],
        org: org.slug,
        visibility: visibility
      )

    review
  end

  describe "create_review/6 as a service account" do
    test "creates the review in its own org, owned by the service account", %{
      scope: scope,
      org_a: org_a
    } do
      review = sa_review(scope)

      assert review.organization_id == org_a.id
      assert review.service_account_id == Scope.service_account_id(scope)
      assert review.user_id == nil
      assert review.visibility == :organization
    end

    test "accepts its own org slug", %{scope: scope, org_a: org_a} do
      assert sa_review(scope, org: org_a.slug).organization_id == org_a.id
    end

    test "refuses another org's slug, existing or not", %{scope: scope, org_b: org_b} do
      assert {:error, :not_a_member} =
               Reviews.create_review(scope, @files, 0, [], [], org: org_b.slug)

      assert {:error, :not_a_member} =
               Reviews.create_review(scope, @files, 0, [], [], org: "no-such-org")
    end
  end

  describe "check_org_access/2 for a service account" do
    test "allows every review of its own org", %{scope: scope, alice: alice, org_a: org_a} do
      for visibility <- [:organization, :unlisted, :public] do
        assert :ok = Reviews.check_org_access(org_review(alice, org_a, visibility), scope)
      end
    end

    test "refuses other orgs' reviews, public ones included", %{
      scope: scope,
      carol: carol,
      org_b: org_b
    } do
      for visibility <- [:organization, :unlisted, :public] do
        assert {:error, :unauthorized} =
                 Reviews.check_org_access(org_review(carol, org_b, visibility), scope)
      end
    end

    test "refuses personal and anonymous reviews", %{scope: scope, alice: alice} do
      assert {:error, :unauthorized} =
               Reviews.check_org_access(review_fixture(%{user_id: alice.id}), scope)

      assert {:error, :unauthorized} = Reviews.check_org_access(review_fixture(), scope)
    end
  end

  describe "list_reviews_page/2 for a service account" do
    test "lists its org's shared reviews and its own, nothing from other orgs", %{
      scope: scope,
      other_scope: other_scope,
      scope_b: scope_b,
      alice: alice,
      carol: carol,
      org_a: org_a,
      org_b: org_b
    } do
      own_unlisted = sa_review(scope, visibility: :unlisted)
      shared = org_review(alice, org_a, :organization)
      _alice_unlisted = org_review(alice, org_a, :unlisted)
      _other_sa_unlisted = sa_review(other_scope, visibility: :unlisted)
      _org_b = org_review(carol, org_b, :public)
      _sa_b = sa_review(scope_b)

      assert {:ok, page} = Reviews.list_reviews_page(scope, [])
      tokens = page.reviews |> Enum.map(& &1.token) |> MapSet.new()
      assert tokens == MapSet.new([own_unlisted.token, shared.token])

      assert {:ok, same} = Reviews.list_reviews_page(scope, org: org_a.slug)
      assert MapSet.new(same.reviews, & &1.token) == tokens
    end

    test "naming another org is refused", %{scope: scope, org_b: org_b} do
      assert {:error, :not_a_member} = Reviews.list_reviews_page(scope, org: org_b.slug)
    end
  end

  describe "upsert_review/4 and delete_by_delete_token/2 (delete_token rules)" do
    setup %{scope: scope}, do: %{review: sa_review(scope)}

    test "the owning service account can update with its delete_token", %{
      scope: scope,
      review: review
    } do
      files = [%{"path" => "plan.md", "content" => "# Plan v2"}]

      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => files
               })
    end

    test "delete_token alone is refused on a service-account review", %{
      review: review,
      alice: alice
    } do
      payload = %{"files" => [%{"path" => "plan.md", "content" => "hijack"}]}

      for scope <- [%Scope{}, Scope.for_user(alice), Scope.for_visitor("anon")] do
        assert {:error, :forbidden} =
                 Reviews.upsert_review(scope, review.token, review.delete_token, payload)

        assert {:error, :forbidden} = Reviews.delete_by_delete_token(scope, review.delete_token)
      end

      assert {:error, :forbidden} = Reviews.delete_by_delete_token(review.delete_token)
      assert Repo.get(Review, review.id)
    end

    test "another service account cannot use the delete_token", %{
      other_scope: other_scope,
      review: review
    } do
      assert {:error, :forbidden} =
               Reviews.upsert_review(other_scope, review.token, review.delete_token, %{})

      assert {:error, :forbidden} =
               Reviews.delete_by_delete_token(other_scope, review.delete_token)
    end

    test "a service account cannot touch a user's review even with its delete_token", %{
      scope: scope,
      alice: alice,
      org_a: org_a
    } do
      review = org_review(alice, org_a, :organization)

      assert {:error, :forbidden} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{})

      assert {:error, :forbidden} = Reviews.delete_by_delete_token(scope, review.delete_token)
    end

    test "the owning service account can delete with its delete_token", %{
      scope: scope,
      review: review
    } do
      assert :ok = Reviews.delete_by_delete_token(scope, review.delete_token)
      refute Repo.get(Review, review.id)
    end
  end

  describe "comment ownership for a service account" do
    test "edits and deletes only its own comments", %{
      scope: scope,
      other_scope: other_scope,
      alice: alice,
      org_a: org_a
    } do
      review = org_review(alice, org_a, :organization)
      {:ok, own} = Reviews.create_comment(scope, review, valid_comment_attrs())
      {:ok, others} = Reviews.create_comment(other_scope, review, valid_comment_attrs())
      {:ok, humans} = Reviews.create_comment(Scope.for_user(alice), review, valid_comment_attrs())

      assert own.service_account_id == Scope.service_account_id(scope)
      assert own.user_id == nil
      assert own.author_display_name =~ "[bot]"

      assert {:ok, _} = Reviews.update_comment(scope, own.id, "edited")
      assert {:error, :unauthorized} = Reviews.update_comment(scope, others.id, "edited")
      assert {:error, :unauthorized} = Reviews.update_comment(scope, humans.id, "edited")
      assert {:error, :unauthorized} = Reviews.delete_comment(scope, humans.id)
      assert {:error, :unauthorized} = Reviews.update_comment(Scope.for_user(alice), own.id, "x")
      assert {:ok, _} = Reviews.delete_comment(scope, own.id)
    end

    test "cannot resolve others' comments, even on a review it created", %{
      scope: scope,
      alice: alice
    } do
      review = sa_review(scope)
      {:ok, own} = Reviews.create_comment(scope, review, valid_comment_attrs())
      {:ok, humans} = Reviews.create_comment(Scope.for_user(alice), review, valid_comment_attrs())

      assert {:ok, %{resolved: true}} = Reviews.resolve_comment(scope, own.id, true, review.id)

      assert {:error, :unauthorized} =
               Reviews.resolve_comment(scope, humans.id, true, review.id)
    end

    test "counts as logged in on logged_in_only reviews", %{scope: scope} do
      review =
        scope
        |> sa_review()
        |> Ecto.Changeset.change(comment_policy: :logged_in_only)
        |> Repo.update!()

      assert {:ok, _} = Reviews.create_comment(scope, review, valid_comment_attrs())
    end
  end
end
