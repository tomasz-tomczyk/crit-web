defmodule Crit.ServiceAccountSchemaTest do
  @moduledoc "Database rules added for service accounts and responses."
  use Crit.DataCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.{Repo, Review, ReviewResponse, Reviews}

  @files [%{"path" => "a.md", "content" => "# A"}]

  setup do
    user = oauth_user_fixture()
    org = organization_fixture(user)
    sa = service_account_fixture(org)
    {:ok, review} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [], [])
    %{user: user, sa: sa, review: review}
  end

  test "a review cannot belong to both a user and a service account", %{
    user: user,
    review: review
  } do
    assert_raise Ecto.ConstraintError, ~r/reviews_single_owner_check/, fn ->
      review |> Ecto.Changeset.change(user_id: user.id) |> Repo.update!()
    end
  end

  test "deleting a service account keeps its reviews, without an owner", %{sa: sa, review: review} do
    Repo.delete!(sa)

    kept = Repo.get!(Review, review.id)
    assert kept.service_account_id == nil
    assert kept.organization_id
  end

  test "a response needs exactly one author", %{user: user, sa: sa, review: review} do
    base = %ReviewResponse{
      review_id: review.id,
      review_round: 0,
      submitted_at: DateTime.utc_now()
    }

    assert {:error, changeset} =
             base |> ReviewResponse.create_changeset(%{state: :approved}) |> Repo.insert()

    assert %{user_id: ["a response needs exactly one author"]} = errors_on(changeset)

    assert {:error, _} =
             %{base | user_id: user.id, service_account_id: sa.id}
             |> ReviewResponse.create_changeset(%{state: :approved})
             |> Repo.insert()

    assert {:ok, response} =
             %{base | service_account_id: sa.id}
             |> ReviewResponse.create_changeset(%{state: :commented})
             |> Repo.insert()

    assert response.state == :commented
  end

  test "new comments are not pending", %{review: review, sa: sa} do
    {:ok, comment} =
      Reviews.create_comment(service_account_scope(sa), review, %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "hi"
      })

    refute comment.pending
    assert comment.response_id == nil
  end
end
