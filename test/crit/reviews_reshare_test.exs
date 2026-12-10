defmodule Crit.ReviewsReshareTest do
  @moduledoc """
  Re-sharing with an explicit `comments` list after `crit fetch`. Comments
  written on the web come back with `web_id` (their crit-web id) and are
  updated in place: same id, same author, same response link.
  """
  use Crit.DataCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Comment, Repo, ReviewResponse, Reviews}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    sharer = oauth_user_fixture(%{name: "Sharer"})
    reviewer = oauth_user_fixture(%{name: "Reviewer"})
    sharer_scope = Scope.for_user(sharer)

    {:ok, review} =
      Reviews.create_review(
        sharer_scope,
        @files,
        1,
        [line_comment(%{"user_id" => sharer.id, "external_id" => "c1", "body" => "mine"})],
        []
      )

    {:ok, web} =
      Reviews.create_comment(Scope.for_user(reviewer), review, %{
        "start_line" => 4,
        "end_line" => 4,
        "body" => "reviewer note",
        "scope" => "line"
      })

    %{sharer: sharer, reviewer: reviewer, scope: sharer_scope, review: review, web: web}
  end

  defp line_comment(attrs) do
    Map.merge(
      %{"file" => "plan.md", "start_line" => 3, "end_line" => 3, "body" => "tighten this"},
      attrs
    )
  end

  # What the CLI sends back for a comment it fetched from the web.
  defp fetched(%Comment{} = web, attrs \\ %{}) do
    line_comment(
      Map.merge(
        %{
          "external_id" => "web-1",
          "web_id" => web.id,
          "user_id" => web.user_id,
          "start_line" => web.start_line,
          "end_line" => web.end_line,
          "body" => web.body
        },
        attrs
      )
    )
  end

  defp own(attrs \\ %{}),
    do: line_comment(Map.merge(%{"external_id" => "c1", "body" => "mine"}, attrs))

  defp reshare(scope, review, comments) do
    assert {:ok, _, _} =
             Reviews.upsert_review(scope, review.token, review.delete_token, %{
               "files" => @files,
               "comments" => comments
             })

    Reviews.list_comments(review)
  end

  defp submit_response!(review, %Comment{} = comment, user) do
    response =
      Repo.insert!(%ReviewResponse{
        review_id: review.id,
        review_round: 1,
        state: :commented,
        submitted_at: DateTime.utc_now(),
        user_id: user.id
      })

    comment |> Ecto.Changeset.change(response_id: response.id) |> Repo.update!()
    response
  end

  describe "a comment fetched from the web, re-shared with web_id" do
    test "keeps its id, author, author_type, response link and body",
         %{scope: scope, review: review, web: web, reviewer: reviewer} do
      response = submit_response!(review, web, reviewer)

      comments =
        reshare(scope, review, [
          own(),
          fetched(web, %{"body" => "the sharer's copy", "resolved" => true})
        ])

      kept = Enum.find(comments, &(&1.id == web.id))
      assert kept, "the reviewer's comment was re-created"
      assert kept.user_id == reviewer.id
      assert kept.author_identity == nil
      assert Comment.author_type(kept) == "user"
      assert kept.author_display_name == web.author_display_name
      assert kept.response_id == response.id
      refute kept.pending
      assert kept.body == "reviewer note"
      assert kept.resolved
      assert length(comments) == 2

      assert Repo.all(from c in Comment, where: c.response_id == ^response.id, select: c.id) ==
               [web.id]
    end

    test "takes the payload's line position",
         %{scope: scope, review: review, web: web} do
      [_, moved] =
        reshare(scope, review, [own(), fetched(web, %{"start_line" => 3, "end_line" => 3})])
        |> Enum.sort_by(&(&1.id == web.id))

      assert moved.id == web.id
      assert moved.start_line == 3
    end

    test "keeps an anonymous visitor's comment as theirs", %{scope: scope, review: review} do
      {:ok, guest} =
        Reviews.create_comment(Scope.for_visitor("visitor-1", "Guest"), review, %{
          "start_line" => 3,
          "end_line" => 3,
          "body" => "guest note",
          "scope" => "line"
        })

      comments =
        reshare(scope, review, [fetched(guest, %{"body" => "changed", "author" => "Sharer"})])

      assert [kept] = comments
      assert kept.id == guest.id
      assert kept.author_identity == "visitor-1"
      assert kept.author_display_name == "Guest"
      assert kept.user_id == nil
      assert kept.body == "guest note"
    end

    test "never names a draft: it stays as it is and the entry is a new comment",
         %{scope: scope, review: review, web: web, reviewer: reviewer} do
      web |> Ecto.Changeset.change(pending: true) |> Repo.update!()

      comments = reshare(scope, review, [own(), fetched(web, %{"body" => "copy"})])

      refute Enum.any?(comments, &(&1.id == web.id))
      draft = Repo.get!(Comment, web.id)
      assert draft.pending
      assert draft.body == "reviewer note"
      assert draft.user_id == reviewer.id
    end

    test "the sharer's own web comment takes the payload body",
         %{scope: scope, review: review, sharer: sharer} do
      {:ok, mine_on_web} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 3,
          "end_line" => 3,
          "body" => "typed on the web",
          "scope" => "line"
        })

      comments =
        reshare(scope, review, [
          fetched(mine_on_web, %{"external_id" => "web-2", "body" => "edited in the CLI"})
        ])

      assert [kept] = comments
      assert kept.id == mine_on_web.id
      assert kept.user_id == sharer.id
      assert kept.body == "edited in the CLI"
      assert kept.external_id == "web-2"
    end

    test "a second payload entry with the same web_id is a new comment",
         %{scope: scope, review: review, web: web, reviewer: reviewer} do
      comments =
        reshare(scope, review, [
          fetched(web),
          fetched(web, %{"external_id" => "web-2", "body" => "copy"})
        ])

      assert [kept, copy] = Enum.sort_by(comments, &(&1.id != web.id))
      assert kept.id == web.id
      assert kept.user_id == reviewer.id
      assert copy.body == "copy"
      assert copy.user_id == nil
      assert copy.author_identity == "imported"
    end
  end

  describe "web_id is trusted only within the review" do
    test "a web_id from another review names nothing",
         %{scope: scope, review: review, reviewer: reviewer} do
      {:ok, other} = Reviews.create_review(scope, @files, 1, [], [])

      {:ok, elsewhere} =
        Reviews.create_comment(Scope.for_user(reviewer), other, %{
          "start_line" => 3,
          "end_line" => 3,
          "body" => "on the other review",
          "scope" => "line"
        })

      comments = reshare(scope, review, [fetched(elsewhere, %{"body" => "moved here"})])

      assert [new] = comments
      refute new.id == elsewhere.id
      assert new.review_id == review.id
      assert new.body == "moved here"
      assert new.user_id == nil
      assert new.author_identity == "imported"

      untouched = Repo.get!(Comment, elsewhere.id)
      assert untouched.review_id == other.id
      assert untouched.body == "on the other review"
      assert untouched.user_id == reviewer.id
    end

    test "a payload can't change the author through web_id",
         %{scope: scope, review: review, web: web, sharer: sharer, reviewer: reviewer} do
      [mine] = Reviews.list_comments(review) |> Enum.filter(&(&1.external_id == "c1"))

      comments =
        reshare(scope, review, [
          fetched(web, %{"user_id" => sharer.id, "author" => "Sharer"}),
          own(%{"web_id" => mine.id, "user_id" => reviewer.id})
        ])

      by_id = Map.new(comments, &{&1.id, &1})
      assert by_id[web.id].user_id == reviewer.id
      assert by_id[web.id].author_display_name == web.author_display_name
      assert by_id[mine.id].user_id == sharer.id
      assert map_size(by_id) == 2
    end

    test "a non-UUID web_id names nothing", %{scope: scope, review: review, web: web} do
      comments = reshare(scope, review, [own(), fetched(web, %{"web_id" => "not-a-uuid"})])

      refute Enum.any?(comments, &(&1.id == web.id))
      assert length(comments) == 2
    end
  end

  describe "replies fetched from the web" do
    setup %{review: review, web: web, reviewer: reviewer, sharer: sharer} do
      {:ok, their_reply} =
        Reviews.create_reply(Scope.for_user(reviewer), web.id, %{"body" => "and this"}, review.id)

      {:ok, my_reply} =
        Reviews.create_reply(Scope.for_user(sharer), web.id, %{"body" => "will do"}, review.id)

      %{their_reply: their_reply, my_reply: my_reply}
    end

    test "keep their id, author and body; the sharer's own reply takes the payload body",
         %{
           scope: scope,
           review: review,
           web: web,
           reviewer: reviewer,
           sharer: sharer,
           their_reply: their_reply,
           my_reply: my_reply
         } do
      comments =
        reshare(scope, review, [
          own(),
          fetched(web, %{
            "replies" => [
              %{
                "web_id" => their_reply.id,
                "external_id" => "web-1-r1",
                "user_id" => sharer.id,
                "body" => "rewritten"
              },
              %{"web_id" => my_reply.id, "external_id" => "web-1-r2", "body" => "done"},
              %{"external_id" => "rp_new", "user_id" => sharer.id, "body" => "new reply"}
            ]
          })
        ])

      parent = Enum.find(comments, &(&1.id == web.id))
      by_body = Map.new(parent.replies, &{&1.body, &1})

      assert by_body["and this"].id == their_reply.id
      assert by_body["and this"].user_id == reviewer.id
      assert by_body["done"].id == my_reply.id
      assert by_body["done"].user_id == sharer.id
      assert by_body["new reply"].user_id == sharer.id
      assert map_size(by_body) == 3
    end

    test "match only under the comment their parent matched",
         %{scope: scope, review: review, web: web, their_reply: their_reply} do
      comments =
        reshare(scope, review, [
          own(%{"replies" => [%{"web_id" => their_reply.id, "body" => "and this"}]}),
          fetched(web)
        ])

      parent = Enum.find(comments, &(&1.id == web.id))
      assert parent.replies == []

      mine = Enum.find(comments, &(&1.external_id == "c1"))
      assert [moved] = mine.replies
      refute moved.id == their_reply.id
      assert moved.user_id == nil
    end

    test "a reply moved by external_id keeps its author's words",
         %{scope: scope, review: review, web: web, reviewer: reviewer, their_reply: their_reply} do
      their_reply |> Ecto.Changeset.change(external_id: "rp_theirs") |> Repo.update!()

      comments =
        reshare(scope, review, [
          own(%{"replies" => [%{"external_id" => "rp_theirs", "body" => "forged words"}]}),
          fetched(web)
        ])

      mine = Enum.find(comments, &(&1.external_id == "c1"))
      assert [moved] = mine.replies
      assert moved.user_id == reviewer.id
      assert moved.body == "and this"
    end

    test "the sharer's own reply moved by external_id takes the payload body",
         %{scope: scope, review: review, web: web, sharer: sharer, my_reply: my_reply} do
      my_reply |> Ecto.Changeset.change(external_id: "rp_mine") |> Repo.update!()

      comments =
        reshare(scope, review, [
          own(%{"replies" => [%{"external_id" => "rp_mine", "body" => "edited"}]}),
          fetched(web)
        ])

      mine = Enum.find(comments, &(&1.external_id == "c1"))
      assert [moved] = mine.replies
      assert moved.user_id == sharer.id
      assert moved.body == "edited"
    end

    test "left out of the payload are deleted",
         %{scope: scope, review: review, web: web} do
      comments = reshare(scope, review, [fetched(web)])
      assert [%{replies: []}] = comments
    end
  end

  describe "an old CLI payload (no web_id)" do
    test "replaces a web comment as before", %{scope: scope, review: review, web: web} do
      comments = reshare(scope, review, [own(), fetched(web) |> Map.delete("web_id")])

      refute Enum.any?(comments, &(&1.id == web.id))
      new = Enum.find(comments, &(&1.external_id == "web-1"))
      assert new.body == "reviewer note"
      assert new.user_id == nil
      assert new.author_identity == "imported"
    end

    test "matches by external_id and keeps the row",
         %{scope: scope, review: review, sharer: sharer} do
      [mine] = Reviews.list_comments(review) |> Enum.filter(&(&1.external_id == "c1"))

      comments =
        reshare(scope, review, [own(%{"body" => "edited", "user_id" => sharer.id})])

      assert [kept] = comments
      assert kept.id == mine.id
      assert kept.body == "edited"
      assert kept.user_id == sharer.id
    end

    test "can't take over a comment by external_id",
         %{review: review, sharer: sharer, reviewer: reviewer} do
      # A comment the reviewer shared from their own CLI, then re-shared by
      # someone holding the delete token who claims it.
      [mine] = Reviews.list_comments(review) |> Enum.filter(&(&1.external_id == "c1"))

      comments =
        reshare(Scope.for_user(reviewer), review, [
          own(%{"body" => "rewritten", "user_id" => reviewer.id})
        ])

      assert [kept] = comments
      assert kept.id == mine.id
      assert kept.user_id == sharer.id
      assert kept.body == "mine"
    end

    test "an anonymous sharer's imported comment stays imported when they log in",
         %{reviewer: reviewer} do
      {:ok, review} =
        Reviews.create_review(Scope.for_visitor("cli"), @files, 1, [own()], [])

      comments =
        reshare(Scope.for_user(reviewer), review, [
          own(%{"body" => "edited", "user_id" => reviewer.id})
        ])

      assert [kept] = comments
      assert kept.user_id == nil
      assert kept.author_identity == "imported"
      assert kept.body == "edited"
    end
  end

  describe "a service account's re-share" do
    test "can't change a person's comment named by web_id", %{sharer: sharer} do
      org = organization_fixture(sharer)
      sa = service_account_fixture(org, %{"name" => "ci-agent"})
      sa_scope = service_account_scope(sa)

      {:ok, review} = Reviews.create_review(sa_scope, @files, 1, [own()], [])

      {:ok, human} =
        Reviews.create_comment(Scope.for_user(sharer), review, %{
          "start_line" => 4,
          "end_line" => 4,
          "body" => "please fix",
          "scope" => "line"
        })

      comments =
        reshare(sa_scope, review, [
          own(),
          fetched(human, %{"body" => "rewritten", "resolved" => true})
        ])

      kept = Enum.find(comments, &(&1.id == human.id))
      assert kept.body == "please fix"
      refute kept.resolved
      assert kept.user_id == sharer.id
      assert length(comments) == 2
    end
  end
end
