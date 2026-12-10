defmodule Crit.ReviewsBotAttributionTest do
  @moduledoc """
  Share-payload comments from a service account are attributed to it
  ("<name>[bot]"), keep that attribution across re-shares, and report an
  `author_type`.
  """
  use Crit.DataCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Comment, Output, Reviews}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    alice = oauth_user_fixture(%{name: "Alice"})
    org = organization_fixture(alice)
    sa = service_account_fixture(org, %{"name" => "ci-agent"})
    %{alice: alice, org: org, sa: sa, scope: service_account_scope(sa)}
  end

  defp line_comment(attrs) do
    Map.merge(
      %{
        "file" => "plan.md",
        "start_line" => 3,
        "end_line" => 3,
        "body" => "tighten this",
        "external_id" => "c1"
      },
      attrs
    )
  end

  defp comments(review), do: Reviews.list_comments(review)

  describe "create_review/6 with payload comments" do
    test "a service account's payload comments and replies are attributed to it",
         %{scope: scope, sa: sa} do
      payload_comment =
        line_comment(%{
          "author" => "Alice",
          "user_id" => "someone-else",
          "replies" => [%{"body" => "and this", "author" => "Bob", "external_id" => "r1"}]
        })

      {:ok, review} = Reviews.create_review(scope, @files, 1, [payload_comment], [])

      [comment] = comments(review)
      assert comment.service_account_id == sa.id
      assert comment.user_id == nil
      assert comment.author_identity == nil
      assert comment.author_display_name == "ci-agent[bot]"

      [reply] = comment.replies
      assert reply.service_account_id == sa.id
      assert reply.author_display_name == "ci-agent[bot]"

      json = Reviews.serialize_comment(comment)
      assert json.author_type == "service_account"
      assert json.author_display_name == "ci-agent[bot]"
      assert hd(json.replies).author_type == "service_account"
    end

    test "user and anonymous comments report their author_type", %{alice: alice} do
      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(alice),
          @files,
          1,
          [
            line_comment(%{"user_id" => alice.id, "external_id" => "mine"}),
            line_comment(%{"author" => "Someone", "external_id" => "theirs"})
          ],
          []
        )

      types =
        review
        |> comments()
        |> Map.new(fn c -> {c.external_id, Reviews.serialize_comment(c).author_type} end)

      assert types == %{"mine" => "user", "theirs" => "identity"}
    end
  end

  describe "payload author names ending in [bot]" do
    test "are stripped for a user sharer, on their own and on others' comments",
         %{alice: alice} do
      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(alice),
          @files,
          1,
          [
            line_comment(%{
              "user_id" => alice.id,
              "author_display_name" => "Alice[bot]",
              "external_id" => "mine"
            }),
            line_comment(%{
              "author" => "ci-agent [BOT]",
              "external_id" => "theirs",
              "replies" => [%{"body" => "ok", "author" => "[bot]", "external_id" => "r1"}]
            })
          ],
          []
        )

      by_id = review |> comments() |> Map.new(&{&1.external_id, &1})

      assert by_id["mine"].author_display_name == "Alice"
      assert by_id["theirs"].author_display_name == "ci-agent"
      assert by_id["theirs"].service_account_id == nil
      [reply] = by_id["theirs"].replies
      assert reply.author_display_name == nil
      refute Reviews.serialize_comment(by_id["theirs"]).author_display_name =~ "[bot]"
    end

    test "are stripped for an anonymous sharer" do
      {:ok, review} =
        Reviews.create_review(
          Scope.for_visitor("visitor-1"),
          @files,
          1,
          [line_comment(%{"author" => "helper[bot]"})],
          []
        )

      [comment] = comments(review)
      assert comment.author_display_name == "helper"
      assert Reviews.serialize_comment(comment).author_type == "identity"
    end

    test "are stripped on an anonymous re-share too", %{alice: alice} do
      {:ok, review} = Reviews.create_review(Scope.for_user(alice), @files, 1, [], [])

      payload = %{"files" => @files, "comments" => [line_comment(%{"author" => "Bob[bot]"})]}

      assert {:ok, _, _} =
               Reviews.upsert_review(
                 Scope.for_visitor("visitor-1"),
                 review.token,
                 review.delete_token,
                 payload
               )

      [comment] = comments(review)
      assert comment.author_display_name == "Bob"
    end
  end

  describe "upsert_review/4 re-shares" do
    test "a service account's re-share keeps its attribution", %{scope: scope, sa: sa} do
      {:ok, review} = Reviews.create_review(scope, @files, 1, [line_comment(%{})], [])

      payload = %{
        "files" => @files,
        "comments" => [line_comment(%{"body" => "edited", "author" => "renamed"})]
      }

      assert {:ok, _, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, payload)

      [comment] = comments(review)
      assert comment.body == "edited"
      assert comment.service_account_id == sa.id
      assert comment.author_display_name == "ci-agent[bot]"
    end

    test "a user's re-share keeps a service account's comment as the bot's",
         %{alice: alice, scope: scope, sa: sa} do
      user_scope = Scope.for_user(alice)

      {:ok, review} =
        Reviews.create_review(user_scope, @files, 1, [line_comment(%{"user_id" => alice.id})], [])

      # The service account replies through the comment API.
      [comment] = comments(review)

      {:ok, _reply} =
        Reviews.create_reply(scope, comment.id, %{"body" => "on it"}, review.id)

      [comment] = comments(review)
      [reply] = comment.replies
      assert reply.service_account_id == sa.id

      reply =
        reply
        |> Ecto.Changeset.change(external_id: "rp_bot")
        |> Crit.Repo.update!()

      # `crit fetch` then re-share from the user's CLI: the reply comes back
      # with its external id and whatever name the CLI has cached.
      payload = %{
        "files" => @files,
        "comments" => [
          line_comment(%{
            "user_id" => alice.id,
            "replies" => [
              %{"body" => "on it", "author" => "Alice", "external_id" => reply.external_id}
            ]
          })
        ]
      }

      assert {:ok, _, _} =
               Reviews.upsert_review(user_scope, review.token, review.delete_token, payload)

      [comment] = comments(review)
      assert comment.user_id == alice.id
      [reply] = comment.replies
      assert reply.service_account_id == sa.id
      assert reply.user_id == nil
      assert reply.author_display_name == "ci-agent[bot]"
    end

    test "a service account's re-share leaves an existing anonymous comment alone",
         %{scope: scope, sa: sa} do
      {:ok, review} = Reviews.create_review(scope, @files, 1, [], [])

      {:ok, _} =
        Reviews.create_comment(
          Scope.for_visitor("visitor-1", "Guest"),
          review,
          %{"start_line" => 3, "end_line" => 3, "body" => "guest note", "scope" => "line"}
        )

      [guest] = comments(review)

      # The guest comment's external id is its own id (what `crit fetch`
      # writes back); give it one so the payload can match it.
      guest
      |> Ecto.Changeset.change(external_id: "g1")
      |> Crit.Repo.update!()

      payload = %{
        "files" => @files,
        "comments" => [
          line_comment(%{"external_id" => "g1", "body" => "guest note", "author" => "x"}),
          line_comment(%{"external_id" => "new"})
        ]
      }

      assert {:ok, _, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, payload)

      by_id = review |> comments() |> Map.new(&{&1.external_id, &1})
      assert by_id["g1"].service_account_id == nil
      assert by_id["g1"].author_identity == "visitor-1"
      assert by_id["g1"].author_display_name == "Guest"
      assert by_id["new"].service_account_id == sa.id
    end

    test "a service account's re-share can't rewrite, resolve or drop a person's comment",
         %{scope: scope, sa: sa, alice: alice} do
      {:ok, review} = Reviews.create_review(scope, @files, 1, [line_comment(%{})], [])

      {:ok, human} =
        Reviews.create_comment(Scope.for_user(alice), review, %{
          "start_line" => 4,
          "end_line" => 4,
          "body" => "please fix",
          "scope" => "line"
        })

      # What the agent sends back after `crit fetch`: the web comment carries
      # its web id as external_id, rewritten and resolved, plus a reply.
      fetched_human =
        line_comment(%{
          "external_id" => human.id,
          "start_line" => 4,
          "end_line" => 4,
          "body" => "rewritten",
          "resolved" => true,
          "replies" => [%{"body" => "done", "external_id" => "bot-reply"}]
        })

      own = line_comment(%{"resolved" => true})

      assert {:ok, _, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => @files,
                 "comments" => [own, fetched_human]
               })

      by_id = review |> comments() |> Map.new(&{&1.id, &1})
      kept = by_id[human.id]
      assert kept.body == "please fix"
      refute kept.resolved
      assert kept.user_id == alice.id
      assert [%{body: "done", service_account_id: sa_id}] = kept.replies
      assert sa_id == sa.id

      assert [bot] = Enum.filter(Map.values(by_id), &(&1.service_account_id == sa.id))
      assert bot.resolved

      # Leaving it out of the payload doesn't delete it either.
      assert {:ok, _, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [
                   %{"path" => "plan.md", "content" => "# Plan\n\nStep 0\nStep 1\nStep 2"}
                 ],
                 "comments" => []
               })

      assert [%{id: id, body: "please fix", start_line: 5}] = comments(review)
      assert id == human.id
    end

    test "a user's re-share still replaces every comment", %{alice: alice, org: org} do
      _ = org
      user_scope = Scope.for_user(alice)
      {:ok, review} = Reviews.create_review(user_scope, @files, 1, [line_comment(%{})], [])

      assert {:ok, _, _} =
               Reviews.upsert_review(user_scope, review.token, review.delete_token, %{
                 "files" => @files,
                 "comments" => []
               })

      assert comments(review) == []
    end
  end

  describe "Output export" do
    test "shows the [bot] name and author_type", %{scope: scope} do
      {:ok, review} =
        Reviews.create_review(
          scope,
          @files,
          1,
          [line_comment(%{"replies" => [%{"body" => "r", "external_id" => "r1"}]})],
          []
        )

      review_comments = comments(review)
      files = Enum.map(@files, &%{path: &1["path"], content: &1["content"]})

      json = Output.multi_file_comments_json(review, files, review_comments, "https://x")
      [exported] = json.files["plan.md"].comments
      assert exported.author == "ci-agent[bot]"
      assert exported.author_type == "service_account"
      assert hd(exported.replies).author_type == "service_account"

      assert Output.generate_multi_file_review_md(files, review_comments) =~ "ci-agent[bot]"
    end
  end

  describe "Comment.author_type/1" do
    test "prefers the service account, then the user" do
      assert Comment.author_type(%Comment{service_account_id: Ecto.UUID.generate()}) ==
               "service_account"

      assert Comment.author_type(%Comment{user_id: Ecto.UUID.generate()}) == "user"
      assert Comment.author_type(%Comment{author_identity: "imported"}) == "identity"
    end
  end
end
