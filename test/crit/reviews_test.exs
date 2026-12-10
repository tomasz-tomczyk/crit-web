defmodule Crit.ReviewsTest do
  use Crit.DataCase, async: true

  alias Crit.{Repo, Review, Reviews}
  alias Crit.Accounts.Scope

  import Crit.ReviewsFixtures

  defp insert_user!(attrs \\ %{}) do
    base = %{
      provider: "test",
      provider_uid: "uid-#{System.unique_integer([:positive])}",
      email: "u-#{System.unique_integer([:positive])}@example.com",
      name: "Alex"
    }

    %Crit.User{}
    |> Crit.User.oauth_changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp anon_scope(identity \\ nil, display_name \\ nil) do
    Scope.for_visitor(identity || "anon-#{System.unique_integer([:positive])}", display_name)
  end

  defp default_files, do: [%{"path" => "test.md", "content" => "# Hello"}]

  describe "display_filename/1" do
    test "prefers a persisted nonblank title" do
      review = %Review{
        title: "artifacts/reports/checkout.html",
        files: [%{file_path: "index.html"}]
      }

      assert Reviews.display_filename(review) == "artifacts/reports/checkout.html"
    end

    test "ignores a blank persisted title" do
      review = %Review{title: "   ", files: [%{file_path: "index.html"}]}

      assert Reviews.display_filename(review) == "index.html"
    end

    test "prefers embedded files, then snapshot, then Review fallback" do
      assert Reviews.display_filename(%{files: [%{file_path: "embedded.md"}]}) == "embedded.md"

      assert Reviews.display_filename(%{files: [%{"file_path" => "string-key.md"}]}) ==
               "string-key.md"

      assert Reviews.display_filename(%{}) == "Review"

      review = review_fixture()
      # Drop the in-memory files assoc so the snapshot/DB path runs.
      bare = %{review | files: nil}
      assert Reviews.display_filename(bare) == "test.md"
    end
  end

  describe "create_review/6" do
    test "stores the original path as the title for preview reviews" do
      assert {:ok, review} =
               Reviews.create_review(
                 anon_scope(),
                 [%{"path" => "index.html", "content" => "<h1>Checkout</h1>"}],
                 0,
                 [],
                 [],
                 review_type: "preview",
                 cli_args: ["preview", "artifacts/reports/checkout.html"]
               )

      assert review.title == "artifacts/reports/checkout.html"
      assert Reviews.display_filename(Reviews.get_by_token(review.token)) == review.title
    end

    test "keeps the original entry path as the artifact and title (#983)" do
      path = "artifacts/reports/checkout.html"

      assert {:ok, review} =
               Reviews.create_review(
                 anon_scope(),
                 [
                   %{"path" => path, "content" => ~s(<link rel="stylesheet" href="app.css">)},
                   %{"path" => "artifacts/reports/app.css", "content" => "body{}"}
                 ],
                 0,
                 [%{"file" => path, "start_line" => 1, "end_line" => 1, "body" => "pin"}],
                 [],
                 review_type: "preview",
                 cli_args: ["preview", path]
               )

      loaded = Reviews.get_by_token(review.token)
      assert review.title == path
      assert Enum.map(loaded.files, & &1.file_path) == [path, "artifacts/reports/app.css"]
      assert Reviews.display_filename(loaded) == path
    end

    test "does not store a title for non-preview reviews" do
      assert {:ok, review} =
               Reviews.create_review(anon_scope(), default_files(), 0, [], [],
                 review_type: "files",
                 cli_args: ["preview", "artifacts/reports/checkout.html"]
               )

      assert review.title == nil
    end

    test "does not store empty or whitespace-only preview paths" do
      for path <- ["", "   "] do
        assert {:ok, review} =
                 Reviews.create_review(
                   anon_scope(),
                   [%{"path" => "index.html", "content" => "<h1>Preview</h1>"}],
                   0,
                   [],
                   [],
                   review_type: "preview",
                   cli_args: ["preview", path]
                 )

        assert review.title == nil
        assert Reviews.display_filename(Reviews.get_by_token(review.token)) == "index.html"
      end
    end

    test "anonymous → user_id nil" do
      scope = anon_scope()
      assert {:ok, review} = Reviews.create_review(scope, default_files(), 0, [])
      assert review.user_id == nil
    end

    test "authenticated → user_id = scope.user.id" do
      user = insert_user!()
      scope = Scope.for_user(user)
      assert {:ok, review} = Reviews.create_review(scope, default_files(), 0, [])
      assert review.user_id == user.id
    end

    test "creates a review with files" do
      scope = anon_scope()
      files = [%{"path" => "test.md", "content" => "# Hello"}]
      {:ok, review} = Reviews.create_review(scope, files, 0, [])

      review = Reviews.get_by_token(review.token)
      assert review.review_round == 0
      assert review.token != nil
      assert review.delete_token != nil
      assert length(review.files) == 1
      assert hd(review.files).file_path == "test.md"
      assert hd(review.files).content == "# Hello"
    end

    test "creates a review with seed comments" do
      scope = anon_scope()
      files = [%{"path" => "test.md", "content" => "# Hello"}]

      comments = [
        %{"file" => "test.md", "start_line" => 1, "end_line" => 2, "body" => "First comment"},
        %{"file" => "test.md", "start_line" => 3, "end_line" => 3, "body" => "Second comment"}
      ]

      {:ok, review} = Reviews.create_review(scope, files, 1, comments)

      loaded = Reviews.list_comments(review)
      assert length(loaded) == 2
      assert Enum.all?(loaded, &(&1.author_identity == "imported"))
    end

    test "returns error for file with invalid content (missing content)" do
      scope = anon_scope()
      files = [%{"path" => "a.go"}]
      assert {:error, %Ecto.Changeset{}} = Reviews.create_review(scope, files, 0, [])
    end

    test "returns error when total size exceeds 10 MB" do
      scope = anon_scope()
      big_content = String.duplicate("x", 5_500_000)

      files = [
        %{"path" => "a.go", "content" => big_content},
        %{"path" => "b.go", "content" => big_content}
      ]

      assert {:error, :total_size_exceeded} = Reviews.create_review(scope, files, 0, [])
    end

    test "creates review with multiple files and per-file comments" do
      scope = anon_scope()

      files = [
        %{"path" => "src/main.go", "content" => "package main"},
        %{"path" => "src/util.go", "content" => "package util"}
      ]

      comments = [
        %{"file" => "src/main.go", "start_line" => 1, "end_line" => 1, "body" => "rename this"},
        %{"file" => "src/util.go", "start_line" => 1, "end_line" => 1, "body" => "nice"}
      ]

      assert {:ok, review} = Reviews.create_review(scope, files, 1, comments)
      assert review.token
      assert review.delete_token

      review = Reviews.get_by_token(review.token)
      assert length(review.files) == 2

      assert Enum.map(review.files, & &1.file_path) |> Enum.sort() == [
               "src/main.go",
               "src/util.go"
             ]

      assert length(review.comments) == 2

      main_comment = Enum.find(review.comments, &(&1.file_path == "src/main.go"))
      assert main_comment.body == "rename this"

      util_comment = Enum.find(review.comments, &(&1.file_path == "src/util.go"))
      assert util_comment.body == "nice"
    end

    test "files are ordered by position" do
      scope = anon_scope()

      files = [
        %{"path" => "z.go", "content" => "z"},
        %{"path" => "a.go", "content" => "a"}
      ]

      {:ok, review} = Reviews.create_review(scope, files, 0, [])
      review = Reviews.get_by_token(review.token)

      assert Enum.map(review.files, & &1.file_path) == ["z.go", "a.go"]
    end

    test "create_review imports comments with resolved and replies" do
      scope = anon_scope()
      files = [%{"path" => "f.md", "content" => "x"}]

      comments = [
        %{
          "file" => "f.md",
          "start_line" => 1,
          "end_line" => 1,
          "body" => "fix this",
          "resolved" => true,
          "replies" => [
            %{"body" => "done", "author_display_name" => "Alice"},
            %{"body" => "verified", "author_display_name" => "Bob"}
          ]
        }
      ]

      {:ok, review} = Reviews.create_review(scope, files, 0, comments)
      review = Reviews.get_by_token(review.token)
      comment = hd(review.comments)

      assert comment.resolved == true
      assert length(comment.replies) == 2
      assert hd(comment.replies).body == "done"
    end

    test "create_review stores external_id on comments" do
      scope = anon_scope()
      files = [%{"path" => "plan.md", "content" => "# Plan"}]

      comments = [
        %{
          "file" => "plan.md",
          "start_line" => 1,
          "end_line" => 1,
          "body" => "fix this",
          "external_id" => "local-c1"
        }
      ]

      {:ok, review} = Reviews.create_review(scope, files, 1, comments, [])
      review = Repo.preload(review, :comments)

      assert hd(review.comments).external_id == "local-c1"
    end

    test "serialize_comment includes external_id" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(
          scope,
          [%{"path" => "plan.md", "content" => "# Plan"}],
          1,
          [
            %{
              "file" => "plan.md",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "test",
              "external_id" => "local-abc"
            }
          ],
          []
        )

      review = Repo.preload(review, :comments)
      serialized = Reviews.serialize_comment(hd(review.comments))

      assert serialized.external_id == "local-abc"
    end

    test "quote_offset round-trips through import, serialize, and export" do
      alias Crit.Output

      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(
          scope,
          [%{"path" => "plan.md", "content" => "first\nsecond\nthird"}],
          1,
          [
            %{
              "file" => "plan.md",
              "start_line" => 2,
              "end_line" => 2,
              "body" => "fix this",
              "quote" => "second",
              "quote_offset" => 14
            }
          ],
          []
        )

      review = Reviews.get_by_token(review.token)
      comment = hd(review.comments)

      assert comment.quote == "second"
      assert comment.quote_offset == 14

      serialized = Reviews.serialize_comment(comment)
      assert serialized.quote_offset == 14

      export =
        Output.multi_file_comments_json(
          review,
          [%{path: "plan.md"}],
          review.comments,
          "http://localhost:4000"
        )

      exported = hd(export.files["plan.md"].comments)
      assert exported.quote_offset == 14
    end

    test "comments referencing non-existent files are still inserted" do
      scope = anon_scope()
      files = [%{"path" => "a.go", "content" => "a"}]

      comments = [
        %{"file" => "nonexistent.go", "start_line" => 1, "end_line" => 1, "body" => "orphan"}
      ]

      {:ok, review} = Reviews.create_review(scope, files, 0, comments)
      review = Reviews.get_by_token(review.token)

      assert length(review.comments) == 1
      assert hd(review.comments).file_path == "nonexistent.go"
    end

    test "cli_args still threads through opts" do
      scope = anon_scope()

      assert {:ok, review} =
               Reviews.create_review(scope, default_files(), 1, [], [], cli_args: ["status"])

      assert review.cli_args == ["status"]
    end
  end

  describe "get_by_token/1" do
    test "returns review with preloaded comments" do
      review = review_fixture()
      _comment = comment_fixture(review)

      found = Reviews.get_by_token(review.token)

      assert found.id == review.id
      assert Ecto.assoc_loaded?(found.comments)
      assert length(found.comments) == 1
    end

    test "returns nil for unknown token" do
      assert Reviews.get_by_token("nonexistent-token") == nil
    end

    test "preloads files in position order" do
      scope = anon_scope()

      files = [
        %{"path" => "c.go", "content" => "c"},
        %{"path" => "a.go", "content" => "a"},
        %{"path" => "b.go", "content" => "b"}
      ]

      {:ok, review} = Reviews.create_review(scope, files, 0, [])
      found = Reviews.get_by_token(review.token)

      assert Ecto.assoc_loaded?(found.files)
      assert Enum.map(found.files, & &1.file_path) == ["c.go", "a.go", "b.go"]
    end
  end

  describe "delete_by_delete_token/1" do
    test "deletes an existing review" do
      review = review_fixture()

      assert :ok = Reviews.delete_by_delete_token(review.delete_token)
      assert Repo.get(Review, review.id) == nil
    end

    test "returns error for unknown token" do
      assert {:error, :not_found} = Reviews.delete_by_delete_token("nonexistent")
    end
  end

  describe "create_comment/4 (scope)" do
    test "anonymous → user_id nil, author_identity = scope.identity" do
      review = review_fixture()
      scope = Scope.for_visitor("ident-anon", "Pat")

      assert {:ok, comment} =
               Reviews.create_comment(scope, review, %{
                 "start_line" => 1,
                 "end_line" => 2,
                 "body" => "Nice!"
               })

      assert comment.body == "Nice!"
      assert comment.user_id == nil
      assert comment.author_identity == "ident-anon"
      assert comment.author_display_name == "Pat"
    end

    test "authenticated → user_id = scope.user.id, author_identity nil" do
      review = review_fixture()
      user = insert_user!()
      scope = Scope.for_user(user)

      assert {:ok, comment} =
               Reviews.create_comment(scope, review, %{
                 "start_line" => 1,
                 "end_line" => 1,
                 "body" => "hi"
               })

      assert comment.user_id == user.id
      assert comment.author_identity == nil
    end

    test "stores file_path when provided in opts" do
      scope = anon_scope("identity1")

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "a.go", "content" => "a"}], 0, [])

      {:ok, comment} =
        Reviews.create_comment(
          scope,
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "hi"},
          file_path: "a.go"
        )

      assert comment.file_path == "a.go"
    end

    test "comment without file_path opt has nil file_path" do
      review = review_fixture()
      scope = anon_scope("identity1")

      {:ok, comment} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "hi"
        })

      assert comment.file_path == nil
    end

    test "invalid attrs return the changeset" do
      review = review_fixture()

      assert {:error, %Ecto.Changeset{} = changeset} =
               Reviews.create_comment(anon_scope("identity1"), review, %{
                 "start_line" => 1,
                 "end_line" => 1,
                 "body" => ""
               })

      assert %{body: [_]} = errors_on(changeset)
    end
  end

  describe "update_comment/3 (scope) — owner check" do
    test "anonymous author can update via matching identity" do
      review = review_fixture()
      scope = Scope.for_visitor("ident-anon", "Pat")

      {:ok, c} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "Original"
        })

      assert {:ok, updated} = Reviews.update_comment(scope, c.id, "Updated body")
      assert updated.body == "Updated body"
    end

    test "different identity cannot update anonymous comment" do
      review = review_fixture()
      a = Scope.for_visitor("a", "A")
      b = Scope.for_visitor("b", "B")

      {:ok, c} =
        Reviews.create_comment(a, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "Original"
        })

      assert {:error, :unauthorized} = Reviews.update_comment(b, c.id, "Hacked")
    end

    test "authenticated author can update own comment" do
      review = review_fixture()
      user = insert_user!()
      scope = Scope.for_user(user)

      {:ok, c} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "Original"
        })

      assert {:ok, updated} = Reviews.update_comment(scope, c.id, "Updated body")
      assert updated.body == "Updated body"
    end
  end

  describe "delete_comment/2 (scope)" do
    test "deletes when identity matches" do
      review = review_fixture()
      scope = Scope.for_visitor("ident-anon")

      {:ok, comment} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "To delete"
        })

      {:ok, _deleted} = Reviews.delete_comment(scope, comment.id)
      assert Reviews.list_comments(review) == []
    end

    test "rejects deletion when identity does not match" do
      review = review_fixture()
      a = Scope.for_visitor("ident-a")
      b = Scope.for_visitor("ident-b")

      {:ok, comment} =
        Reviews.create_comment(a, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "Protected"
        })

      assert {:error, :unauthorized} = Reviews.delete_comment(b, comment.id)
    end
  end

  describe "list_comments/1" do
    test "returns comments ordered by start_line" do
      review = review_fixture()

      comment_fixture(review, %{"start_line" => 5, "end_line" => 5})
      comment_fixture(review, %{"start_line" => 1, "end_line" => 1})
      comment_fixture(review, %{"start_line" => 3, "end_line" => 3})

      comments = Reviews.list_comments(review)
      lines = Enum.map(comments, & &1.start_line)

      assert lines == [1, 3, 5]
    end
  end

  describe "touch_last_activity/1" do
    test "updates timestamp when stale (>1 hour)" do
      review = review_fixture()

      old_time = DateTime.utc_now() |> DateTime.add(-7200, :second) |> DateTime.truncate(:second)

      review
      |> Ecto.Changeset.change(last_activity_at: old_time)
      |> Repo.update!()

      review = Repo.get!(Review, review.id)

      Reviews.touch_last_activity(review)

      refreshed = Repo.get!(Review, review.id)
      assert DateTime.diff(refreshed.last_activity_at, old_time) > 0
    end

    test "does not update timestamp when fresh (<1 hour)" do
      review = review_fixture()

      before = Repo.get!(Review, review.id)
      Reviews.touch_last_activity(before)
      after_touch = Repo.get!(Review, review.id)

      assert DateTime.diff(after_touch.last_activity_at, before.last_activity_at) == 0
    end
  end

  describe "list_reviews_with_counts/0" do
    test "returns empty list when no reviews" do
      assert Reviews.list_reviews_with_counts() == []
    end

    test "returns reviews with counts and first file path" do
      review = review_fixture()
      comment_fixture(review)

      [result] = Reviews.list_reviews_with_counts()

      assert result.token == review.token
      assert result.first_file_path == "test.md"
      assert result.comment_count == 1
      assert result.file_count == 1
      assert result.id == review.id
      assert %DateTime{} = result.last_activity_at
      refute Map.has_key?(result, :delete_token)
    end

    test "sorts by last_activity_at descending" do
      r1 = review_fixture()
      r2 = review_fixture(%{files: [%{"path" => "second.md", "content" => "# Second"}]})

      old_time = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      r1
      |> Ecto.Changeset.change(last_activity_at: old_time)
      |> Repo.update!()

      results = Reviews.list_reviews_with_counts()

      assert length(results) == 2
      assert hd(results).token == r2.token
    end

    test "returns correct counts for multi-file review with comments" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(
          scope,
          [
            %{"path" => "a.go", "content" => "package a"},
            %{"path" => "b.go", "content" => "package b"}
          ],
          0,
          [
            %{"file" => "a.go", "start_line" => 1, "end_line" => 1, "body" => "c1"},
            %{"file" => "a.go", "start_line" => 2, "end_line" => 2, "body" => "c2"},
            %{"file" => "b.go", "start_line" => 1, "end_line" => 1, "body" => "c3"}
          ]
        )

      [result] = Reviews.list_reviews_with_counts()

      assert result.token == review.token
      assert result.comment_count == 3
      assert result.file_count == 2
      assert result.first_file_path == "a.go"
    end
  end

  describe "list_user_reviews_with_counts/1 (scope)" do
    test "returns empty list for anonymous scope" do
      _ = review_fixture()
      assert Reviews.list_user_reviews_with_counts(anon_scope()) == []
    end

    test "returns only the user's reviews for authenticated scope" do
      owner = insert_user!()
      other = insert_user!()
      _user_review = review_fixture(%{user_id: owner.id})
      _other_review = review_fixture(%{user_id: other.id})
      _anon_review = review_fixture()

      [result] = Reviews.list_user_reviews_with_counts(Scope.for_user(owner))
      assert result.user_id == owner.id
    end
  end

  describe "update_display_name/2 (scope)" do
    test "updates display name on all comments by the scope's identity" do
      review = review_fixture()
      identity = Ecto.UUID.generate()
      scope = Scope.for_visitor(identity, "OldName")

      {:ok, _c1} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "First"
        })

      {:ok, _c2} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 2,
          "end_line" => 2,
          "body" => "Second"
        })

      assert :ok = Reviews.update_display_name(scope, "NewName")

      comments = Reviews.list_comments(review)
      assert Enum.all?(comments, &(&1.author_display_name == "NewName"))
    end

    test "does not affect comments by other identities" do
      review = review_fixture()
      scope_a = Scope.for_visitor(Ecto.UUID.generate(), "Alice")
      scope_b = Scope.for_visitor(Ecto.UUID.generate(), "Bob")

      {:ok, _} =
        Reviews.create_comment(scope_a, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "A"
        })

      {:ok, _} =
        Reviews.create_comment(scope_b, review, %{
          "start_line" => 2,
          "end_line" => 2,
          "body" => "B"
        })

      Reviews.update_display_name(scope_a, "Alicia")

      comments = Reviews.list_comments(review)
      a = Enum.find(comments, &(&1.author_identity == scope_a.identity))
      b = Enum.find(comments, &(&1.author_identity == scope_b.identity))

      assert a.author_display_name == "Alicia"
      assert b.author_display_name == "Bob"
    end

    test "updates comments across multiple reviews" do
      review1 = review_fixture()
      review2 = review_fixture(%{files: [%{"path" => "other.md", "content" => "# Other"}]})
      scope = Scope.for_visitor(Ecto.UUID.generate(), "Old")

      {:ok, _} =
        Reviews.create_comment(scope, review1, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "On review 1"
        })

      {:ok, _} =
        Reviews.create_comment(scope, review2, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "On review 2"
        })

      assert :ok = Reviews.update_display_name(scope, "New")

      assert hd(Reviews.list_comments(review1)).author_display_name == "New"
      assert hd(Reviews.list_comments(review2)).author_display_name == "New"
    end

    test "returns :ok when identity has no comments" do
      assert :ok = Reviews.update_display_name(anon_scope(), "Nobody")
    end

    test "no-ops for authenticated scopes" do
      user = insert_user!()
      scope = Scope.for_user(user)
      assert :ok = Reviews.update_display_name(scope, "Anything")
    end
  end

  describe "reviews_for_identity/1 (scope)" do
    test "returns review id and token pairs for the scope's identity" do
      review = review_fixture()
      scope = anon_scope()

      {:ok, _} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "hi"
        })

      assert [{review.id, review.token}] == Reviews.reviews_for_identity(scope)
    end

    test "returns distinct reviews even with multiple comments" do
      review = review_fixture()
      scope = anon_scope()

      {:ok, _} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "one"
        })

      {:ok, _} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 2,
          "end_line" => 2,
          "body" => "two"
        })

      assert [{review.id, review.token}] == Reviews.reviews_for_identity(scope)
    end

    test "returns empty list for identity with no comments" do
      assert [] == Reviews.reviews_for_identity(anon_scope())
    end

    test "returns empty list for authenticated scope" do
      assert [] == Reviews.reviews_for_identity(Scope.for_user(insert_user!()))
    end
  end

  describe "resolve_comment/4 (scope) — gating" do
    setup do
      owner = insert_user!()
      owner_scope = Scope.for_user(owner)
      anon_author_scope = Scope.for_visitor("anon-1", "Anon")
      {:ok, review} = Reviews.create_review(owner_scope, default_files(), 0, [])

      {:ok, anon_comment} =
        Reviews.create_comment(anon_author_scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "anon"
        })

      {:ok, auth_comment} =
        Reviews.create_comment(owner_scope, review, %{
          "start_line" => 2,
          "end_line" => 2,
          "body" => "auth"
        })

      %{owner: owner, review: review, anon_comment: anon_comment, auth_comment: auth_comment}
    end

    test "review owner can resolve any comment", ctx do
      scope = Scope.for_user(ctx.owner)

      assert {:ok, _} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)

      assert {:ok, _} =
               Reviews.resolve_comment(scope, ctx.auth_comment.id, true, ctx.review.id)
    end

    test "anonymous author can resolve own anonymous comment", ctx do
      scope = Scope.for_visitor("anon-1")

      assert {:ok, _} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)
    end

    test "different anonymous viewer cannot resolve", ctx do
      scope = Scope.for_visitor("someone-else")

      assert {:error, :unauthorized} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)
    end

    test "different authenticated user cannot resolve other people's comments", ctx do
      intruder = insert_user!()
      scope = Scope.for_user(intruder)

      assert {:error, :unauthorized} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)
    end

    test "rejects resolving a comment from a different review", ctx do
      scope = Scope.for_user(ctx.owner)
      other_review_id = Ecto.UUID.generate()

      assert {:error, :not_found} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, true, other_review_id)
    end

    test "rejects resolving a reply", %{review: review, owner: owner} do
      scope = Scope.for_user(owner)
      anon_scope = Scope.for_visitor("reply-anon")

      {:ok, parent} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 5,
          "end_line" => 5,
          "body" => "parent"
        })

      {:ok, reply} =
        Reviews.create_reply(anon_scope, parent.id, %{"body" => "done"}, review.id)

      assert {:error, :not_found} = Reviews.resolve_comment(scope, reply.id, true, review.id)
    end

    test "unresolves a resolved comment", ctx do
      scope = Scope.for_user(ctx.owner)
      {:ok, _} = Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)

      assert {:ok, updated} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, false, ctx.review.id)

      assert updated.resolved == false
    end

    test "stamps resolved_round with the review's current round on resolve", ctx do
      scope = Scope.for_user(ctx.owner)
      {:ok, _} = Crit.Repo.update(Ecto.Changeset.change(ctx.review, review_round: 3))

      assert {:ok, updated} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)

      assert updated.resolved == true
      assert updated.resolved_round == 3
    end

    test "clears resolved_round on unresolve", ctx do
      scope = Scope.for_user(ctx.owner)
      {:ok, _} = Crit.Repo.update(Ecto.Changeset.change(ctx.review, review_round: 2))
      {:ok, _} = Reviews.resolve_comment(scope, ctx.anon_comment.id, true, ctx.review.id)

      assert {:ok, updated} =
               Reviews.resolve_comment(scope, ctx.anon_comment.id, false, ctx.review.id)

      assert updated.resolved == false
      assert updated.resolved_round == nil
    end
  end

  describe "reply CRUD (scope)" do
    setup do
      scope = anon_scope("anon-1")
      {:ok, review} = Reviews.create_review(scope, default_files(), 0, [])

      {:ok, comment} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "fix"
        })

      %{review: review, comment: comment, author_scope: scope}
    end

    test "create_reply/4 adds a reply", %{review: review, comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")

      assert {:ok, reply} =
               Reviews.create_reply(scope, comment.id, %{"body" => "done"}, review.id)

      assert reply.body == "done"
      assert reply.author_identity == "id2"
      assert reply.author_display_name == "Bob"
      assert reply.parent_id == comment.id
    end

    test "create_reply/4 returns the changeset for invalid attrs", %{
      review: review,
      comment: comment
    } do
      scope = Scope.for_visitor("id2", "Bob")

      assert {:error, %Ecto.Changeset{} = changeset} =
               Reviews.create_reply(scope, comment.id, %{"body" => ""}, review.id)

      assert %{body: [_]} = errors_on(changeset)
    end

    test "create_reply/4 rejects reply to comment from different review", %{comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")
      other_review_id = Ecto.UUID.generate()

      assert {:error, :not_found} =
               Reviews.create_reply(scope, comment.id, %{"body" => "done"}, other_review_id)
    end

    test "create_reply/4 rejects replying to a reply", %{review: review, comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")

      {:ok, reply} =
        Reviews.create_reply(scope, comment.id, %{"body" => "done"}, review.id)

      other = Scope.for_visitor("id3")

      assert {:error, :not_found} =
               Reviews.create_reply(other, reply.id, %{"body" => "nested"}, review.id)
    end

    test "update_reply/3 updates own reply", %{review: review, comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")
      {:ok, reply} = Reviews.create_reply(scope, comment.id, %{"body" => "done"}, review.id)

      assert {:ok, updated} = Reviews.update_reply(scope, reply.id, "actually not done")
      assert updated.body == "actually not done"
    end

    test "update_reply/3 rejects other's reply", %{review: review, comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")
      {:ok, reply} = Reviews.create_reply(scope, comment.id, %{"body" => "done"}, review.id)

      intruder = Scope.for_visitor("id3")
      assert {:error, :unauthorized} = Reviews.update_reply(intruder, reply.id, "hacked")
    end

    test "delete_reply/2 deletes own reply", %{review: review, comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")
      {:ok, reply} = Reviews.create_reply(scope, comment.id, %{"body" => "done"}, review.id)

      assert {:ok, _} = Reviews.delete_reply(scope, reply.id)
    end

    test "delete_reply/2 rejects other's reply", %{review: review, comment: comment} do
      scope = Scope.for_visitor("id2", "Bob")
      {:ok, reply} = Reviews.create_reply(scope, comment.id, %{"body" => "done"}, review.id)

      intruder = Scope.for_visitor("id3")
      assert {:error, :unauthorized} = Reviews.delete_reply(intruder, reply.id)
    end
  end

  describe "serialize_reply/1" do
    test "returns expected shape" do
      scope = anon_scope("id1")
      {:ok, review} = Reviews.create_review(scope, default_files(), 0, [])

      {:ok, comment} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "parent"
        })

      reply_scope = Scope.for_visitor("id2", "Bob")

      {:ok, reply} =
        Reviews.create_reply(reply_scope, comment.id, %{"body" => "test reply"}, review.id)

      serialized = Reviews.serialize_reply(reply)

      assert serialized.id == reply.id
      assert serialized.body == "test reply"
      assert serialized.author_identity == "id2"
      assert serialized.author_display_name == "Bob"
      assert serialized.author_type == "identity"
      assert Map.has_key?(serialized, :created_at)

      expected_keys =
        MapSet.new([
          :id,
          :body,
          :author_identity,
          :author_display_name,
          :author_type,
          :user_id,
          :created_at
        ])

      assert MapSet.new(Map.keys(serialized)) == expected_keys
    end

    test "formats inserted_at as ISO8601" do
      scope = anon_scope("id1")
      {:ok, review} = Reviews.create_review(scope, default_files(), 0, [])

      {:ok, comment} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "parent"
        })

      reply_scope = Scope.for_visitor("id2")

      {:ok, reply} =
        Reviews.create_reply(reply_scope, comment.id, %{"body" => "reply"}, review.id)

      serialized = Reviews.serialize_reply(reply)
      assert {:ok, _dt, _offset} = DateTime.from_iso8601(serialized.created_at)
    end
  end

  describe "generated flag on round snapshots" do
    test "persists generated: true through create_review" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(
          scope,
          [
            %{"path" => "gen.md", "content" => "auto", "generated" => true},
            %{"path" => "src.md", "content" => "human"}
          ],
          1,
          [],
          []
        )

      reloaded = Reviews.get_by_token(review.token)
      by_path = Map.new(reloaded.files, &{&1.file_path, &1})
      assert by_path["gen.md"].generated == true
      assert by_path["src.md"].generated == false
    end

    test "missing generated key defaults to false" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      reloaded = Reviews.get_by_token(review.token)
      assert hd(reloaded.files).generated == false
    end

    test "upsert_review treats a generated-flag flip as a content change" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(
          scope,
          [%{"path" => "f.md", "content" => "same", "generated" => false}],
          1,
          [],
          []
        )

      {:ok, :updated, updated} =
        Reviews.upsert_review(scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "f.md", "content" => "same", "generated" => true}],
          "comments" => []
        })

      assert updated.review_round == review.review_round + 1
      reloaded = Reviews.get_by_token(review.token)
      assert hd(reloaded.files).generated == true
    end
  end

  describe "lang and file_type view hints on round snapshots" do
    test "persists lang and file_type through create_review" do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [
            %{
              "path" => "site.conf",
              "content" => "server {}",
              "lang" => "nginx",
              "file_type" => "code"
            },
            %{"path" => "notes.txt", "content" => "# Notes", "file_type" => "markdown"}
          ],
          1,
          [],
          []
        )

      by_path = Map.new(Reviews.get_by_token(review.token).files, &{&1.file_path, &1})
      assert %{lang: "nginx", file_type: "code"} = by_path["site.conf"]
      assert %{lang: nil, file_type: "markdown"} = by_path["notes.txt"]
    end

    test "a share without the keys (older CLI) stores nil" do
      {:ok, review} =
        Reviews.create_review(anon_scope(), [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      assert %{lang: nil, file_type: nil} = hd(Reviews.get_by_token(review.token).files)
    end

    test "invalid values drop to nil without failing the share" do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [
            %{
              "path" => "a.txt",
              "content" => "x",
              "lang" => String.duplicate("a", 65),
              "file_type" => "html"
            },
            %{"path" => "b.txt", "content" => "y", "lang" => 42, "file_type" => true},
            %{"path" => "c.txt", "content" => "z", "lang" => "  ", "file_type" => ""}
          ],
          1,
          [],
          []
        )

      files = Reviews.get_by_token(review.token).files
      assert length(files) == 3
      assert Enum.all?(files, &(is_nil(&1.lang) and is_nil(&1.file_type)))
    end

    test "upsert_review with only changed hints updates them in place without a new round" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "site.conf", "content" => "same"}], 1, [], [])

      {:ok, :no_changes, updated} =
        Reviews.upsert_review(scope, review.token, review.delete_token, %{
          "files" => [
            %{
              "path" => "site.conf",
              "content" => "same",
              "lang" => "nginx",
              "file_type" => "code"
            }
          ]
        })

      assert updated.review_round == review.review_round
      assert %{lang: "nginx", file_type: "code"} = hd(Reviews.get_by_token(review.token).files)
    end

    test "upsert_review carries hints onto the new round when content changes" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "site.conf", "content" => "v1"}], 1, [], [])

      {:ok, :updated, updated} =
        Reviews.upsert_review(scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "site.conf", "content" => "v2", "lang" => "nginx"}]
        })

      assert updated.review_round == review.review_round + 1
      assert %{lang: "nginx", file_type: nil} = hd(Reviews.get_by_token(review.token).files)
    end
  end

  describe "review_round_snapshot" do
    test "create_round_snapshot/4 stores file content for a round" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "plan.md", "content" => "v1"}], 1, [], [])

      {:ok, snap} = Reviews.create_round_snapshot(review.id, 1, "plan.md", "v1 content")

      assert snap.review_id == review.id
      assert snap.round_number == 1
      assert snap.file_path == "plan.md"
      assert snap.content == "v1 content"
    end

    test "get_round_snapshots/2 returns a file_path => content map for a round" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "plan.md", "content" => "v1"}], 1, [], [])

      Reviews.create_round_snapshot(review.id, 1, "plan.md", "round 1 content")
      Reviews.create_round_snapshot(review.id, 1, "other.md", "other round 1")
      Reviews.create_round_snapshot(review.id, 2, "plan.md", "round 2 content")

      result = Reviews.get_round_snapshots(review.id, 1)

      assert result == %{"plan.md" => "round 1 content", "other.md" => "other round 1"}
    end
  end

  describe "upsert_review/4 (scope)" do
    test "cannot change a preview title through updated cli_args when content is unchanged" do
      scope = anon_scope()
      files = [%{"path" => "index.html", "content" => "same"}]

      assert {:ok, review} =
               Reviews.create_review(scope, files, 1, [], [],
                 review_type: "preview",
                 cli_args: ["preview", "artifacts/original.html"]
               )

      assert {:ok, :no_changes, updated} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => files,
                 "comments" => [],
                 "cli_args" => ["preview", "artifacts/renamed.html"],
                 "title" => "api-supplied.html"
               })

      assert updated.cli_args == ["preview", "artifacts/renamed.html"]
      assert updated.title == "artifacts/original.html"
      assert Reviews.display_filename(updated) == "artifacts/original.html"
    end

    test "cannot change a preview title when updated content creates a new round" do
      scope = anon_scope()

      assert {:ok, review} =
               Reviews.create_review(
                 scope,
                 [%{"path" => "index.html", "content" => "first"}],
                 1,
                 [],
                 [],
                 review_type: "preview",
                 cli_args: ["preview", "artifacts/original.html"]
               )

      assert {:ok, :updated, updated} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "index.html", "content" => "second"}],
                 "comments" => [],
                 "cli_args" => ["preview", "artifacts/renamed.html"],
                 "title" => "api-supplied.html"
               })

      assert updated.review_round == 2
      assert updated.cli_args == ["preview", "artifacts/renamed.html"]
      assert updated.title == "artifacts/original.html"
      assert Reviews.display_filename(updated) == "artifacts/original.html"
    end

    test "backfills a missing preview title on upsert, keyed by the original path" do
      scope = anon_scope()

      # Created without usable cli_args (e.g. an older CLI) → no title yet.
      assert {:ok, review} =
               Reviews.create_review(
                 scope,
                 [%{"path" => "docs/docs-minimize.html", "content" => "first"}],
                 1,
                 [],
                 [],
                 review_type: "preview"
               )

      assert review.title == nil

      assert {:ok, :no_changes, updated} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "docs/docs-minimize.html", "content" => "first"}],
                 "comments" => [],
                 "cli_args" => ["preview", "docs/docs-minimize.html"]
               })

      assert updated.title == "docs/docs-minimize.html"
      assert Reviews.display_filename(updated) == "docs/docs-minimize.html"
    end

    test "backfills a missing preview title when the upsert creates a new round" do
      scope = anon_scope()

      assert {:ok, review} =
               Reviews.create_review(
                 scope,
                 [%{"path" => "docs/docs-minimize.html", "content" => "first"}],
                 1,
                 [],
                 [],
                 review_type: "preview"
               )

      assert {:ok, :updated, updated} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "docs/docs-minimize.html", "content" => "second"}],
                 "comments" => [],
                 "cli_args" => ["preview", "docs/docs-minimize.html"]
               })

      assert updated.review_round == 2
      assert updated.title == "docs/docs-minimize.html"
    end

    test "does not backfill a title on upsert for non-preview reviews" do
      scope = anon_scope()

      assert {:ok, review} =
               Reviews.create_review(
                 scope,
                 [%{"path" => "plan.md", "content" => "v1"}],
                 1,
                 [],
                 []
               )

      assert {:ok, :no_changes, updated} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "plan.md", "content" => "v1"}],
                 "comments" => [],
                 "cli_args" => ["preview", "plan.html"]
               })

      assert updated.title == nil
    end

    test "rejects upsert with oversize cli_args" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      oversize = for i <- 1..65, do: "arg-#{i}"

      assert {:error, %Ecto.Changeset{} = cs} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "f.md", "content" => "v2"}],
                 "comments" => [],
                 "cli_args" => oversize
               })

      assert {"may not contain more than 64 entries", _} = cs.errors[:cli_args]
    end

    test "rejects upsert with cli_args containing oversize entry (no content change)" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "same"}], 1, [], [])

      huge = String.duplicate("x", 257)

      assert {:error, %Ecto.Changeset{} = cs} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "f.md", "content" => "same"}],
                 "comments" => [],
                 "cli_args" => [huge]
               })

      assert {"each entry may not exceed 256 bytes", _} = cs.errors[:cli_args]
    end

    test "returns {:error, :unauthorized} when delete_token is wrong" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      result =
        Reviews.upsert_review(scope, review.token, "wrong-token", %{
          "files" => [%{"path" => "f.md", "content" => "v2"}],
          "comments" => [],
          "review_round" => 1
        })

      assert result == {:error, :unauthorized}
    end

    test "returns {:ok, :no_changes, review} when content is identical" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "same"}], 1, [], [])

      {:ok, :no_changes, returned} =
        Reviews.upsert_review(scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "f.md", "content" => "same"}],
          "comments" => [],
          "review_round" => 1
        })

      assert returned.id == review.id
      assert returned.review_round == review.review_round
    end

    test "increments review_round when file content changes" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      {:ok, :updated, updated} =
        Reviews.upsert_review(scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "f.md", "content" => "v2"}],
          "comments" => [],
          "review_round" => 1
        })

      assert updated.review_round == review.review_round + 1
    end

    test "preserves initial round content after upsert (no data deleted)" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "old"}], 1, [], [])

      initial_round = review.review_round

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "new"}],
        "comments" => [],
        "review_round" => 1
      })

      snaps = Reviews.get_round_snapshots(review.id, initial_round)
      assert snaps["f.md"] == "old"
    end

    test "get_by_token returns latest round file content after upsert" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "v2 updated"}],
        "comments" => [],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      assert hd(updated.files).content == "v2 updated"
    end

    test "replaces comments and preserves external_id and resolved state" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "f.md",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "addressed",
            "external_id" => "local-c1",
            "resolved" => true
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.external_id == "local-c1"
      assert comment.resolved == true
    end

    test "preserves dom_anchor from payload across re-share" do
      scope = anon_scope()
      anchor = %{"pathname" => "/preview-content", "css_selector" => "body > main > h1"}

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "index.html", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "index.html", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "index.html",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "anchored",
            "external_id" => "local-c1",
            "dom_anchor" => anchor
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.dom_anchor == anchor
    end

    test "carries forward existing dom_anchor when payload omits it (matched by external_id)" do
      scope = anon_scope()
      anchor = %{"pathname" => "/preview-content", "css_selector" => "body > main > h1"}

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "index.html", "content" => "v1"}], 1, [], [])

      # First re-share carries the anchor.
      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "index.html", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "index.html",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "anchored",
            "external_id" => "local-c1",
            "dom_anchor" => anchor
          }
        ],
        "review_round" => 1
      })

      # Second re-share via a payload that lost dom_anchor (e.g. CLI fetch path).
      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "index.html", "content" => "v3"}],
        "comments" => [
          %{
            "file" => "index.html",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "anchored",
            "external_id" => "local-c1"
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.dom_anchor == anchor
    end

    test "preserves author_display_name from payload" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "f.md",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "nice work",
            "author_display_name" => "Tomasz"
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.author_display_name == "Tomasz"
    end

    test "author_display_name is nil when not provided (not defaulted to 'crit')" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "f.md",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "comment without author"
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert is_nil(comment.author_display_name)
    end

    test "falls back to author field when author_display_name is not provided" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "f.md",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "from export",
            "author" => "ExportUser"
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.author_display_name == "ExportUser"
    end

    test "preserves author_display_name on replies during upsert" do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      Reviews.upsert_review(scope, review.token, review.delete_token, %{
        "files" => [%{"path" => "f.md", "content" => "v2"}],
        "comments" => [
          %{
            "file" => "f.md",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "original comment",
            "author_display_name" => "Tomasz",
            "replies" => [
              %{"body" => "reply text", "author_display_name" => "Reviewer"}
            ]
          }
        ],
        "review_round" => 1
      })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.author_display_name == "Tomasz"
      [reply] = comment.replies
      assert reply.author_display_name == "Reviewer"
    end
  end

  describe "resolve_attribution via upsert_review (re-share roundtrip)" do
    # Exercises Reviews.resolve_attribution/3 indirectly through upsert_review,
    # which is the only public path that surfaces it. Each test isolates one
    # branch of the function (first-clause carry-forward, current-user match,
    # blank-payload no-claim, foreign-payload spoof).

    test "re-share by a different sharer preserves the original commenter's user_id" do
      author = insert_user!(%{name: "Alice"})
      sharer = insert_user!(%{name: "Bob"})

      # Initial share: Alice creates a review and posts a comment with external_id.
      # Initial-share path writes user_id = current_user_id from the bearer token
      # (Alice). external_id is what the carry-forward looks up on re-share.
      author_scope = Scope.for_user(author)

      {:ok, review} =
        Reviews.create_review(
          author_scope,
          [%{"path" => "f.md", "content" => "v1"}],
          1,
          [
            %{
              "file" => "f.md",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "alice's note",
              "external_id" => "local-c1",
              "user_id" => author.id
            }
          ],
          []
        )

      review = Reviews.get_by_token(review.token)
      [alice_comment] = review.comments
      assert alice_comment.user_id == author.id

      # Re-share by Bob: same external_id, but Bob is the bearer-token user.
      # The first clause of resolve_attribution must preserve Alice's user_id.
      bob_scope = Scope.for_user(sharer)

      {:ok, _, _} =
        Reviews.upsert_review(bob_scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "f.md", "content" => "v2"}],
          "comments" => [
            %{
              "file" => "f.md",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "alice's note (edited)",
              "external_id" => "local-c1"
            }
          ],
          "review_round" => 1
        })

      updated = Reviews.get_by_token(review.token)
      [carried] = updated.comments
      assert carried.external_id == "local-c1"
      assert carried.user_id == author.id, "expected carry-forward to preserve Alice's user_id"
      assert carried.author_identity == nil
    end

    test "spoofed payload user_id (authenticated sharer claims someone else's id) → NULL" do
      author = insert_user!(%{name: "Alice"})
      sharer = insert_user!(%{name: "Bob"})
      bob_scope = Scope.for_user(sharer)

      # Bob shares a brand-new comment (no roundtrip-matching external_id) but the
      # payload claims user_id = Alice's id. resolve_attribution must drop to
      # NULL with "imported" sentinel — the only trusted attribution is the
      # current_user_id from the bearer.
      {:ok, review} =
        Reviews.create_review(bob_scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      {:ok, _, _} =
        Reviews.upsert_review(bob_scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "f.md", "content" => "v2"}],
          "comments" => [
            %{
              "file" => "f.md",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "spoofed",
              "external_id" => "local-spoof",
              "user_id" => author.id
            }
          ],
          "review_round" => 1
        })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.user_id == nil
      assert comment.author_identity == "imported"
    end

    test "authenticated sharer with blank payload user_id stays NULL (no retroactive claim)" do
      sharer = insert_user!(%{name: "Bob"})
      bob_scope = Scope.for_user(sharer)

      {:ok, review} =
        Reviews.create_review(bob_scope, [%{"path" => "f.md", "content" => "v1"}], 1, [], [])

      # Re-share with a fresh comment whose payload user_id is blank/nil.
      # The "blank → anonymous" branch lets users who logged in mid-flow share
      # earlier anonymous comments without retroactively claiming them.
      {:ok, _, _} =
        Reviews.upsert_review(bob_scope, review.token, review.delete_token, %{
          "files" => [%{"path" => "f.md", "content" => "v2"}],
          "comments" => [
            %{
              "file" => "f.md",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "earlier anon comment",
              "external_id" => "local-anon",
              "user_id" => ""
            }
          ],
          "review_round" => 1
        })

      updated = Reviews.get_by_token(review.token)
      [comment] = updated.comments
      assert comment.user_id == nil
      assert comment.author_identity == "imported"
    end
  end

  describe "delete_review/2 (scope)" do
    test "anonymous → :unauthorized" do
      review = review_fixture()
      assert {:error, :unauthorized} = Reviews.delete_review(anon_scope(), review.id)
    end

    test "authenticated owner → ok" do
      user = insert_user!()
      scope = Scope.for_user(user)
      {:ok, review} = Reviews.create_review(scope, default_files(), 0, [])
      assert :ok = Reviews.delete_review(scope, review.id)
      assert Repo.get(Review, review.id) == nil
    end

    test "different authenticated user → :unauthorized" do
      owner = insert_user!()
      intruder = insert_user!()
      {:ok, review} = Reviews.create_review(Scope.for_user(owner), default_files(), 0, [])
      assert {:error, :unauthorized} = Reviews.delete_review(Scope.for_user(intruder), review.id)
    end

    test "anonymous (user_id == nil) review cannot be deleted by any authenticated user" do
      anon_owner = anon_scope()
      {:ok, review} = Reviews.create_review(anon_owner, default_files(), 0, [])
      auth_user = insert_user!()
      # Anonymous reviews must be deleted via delete_token, not by any authed user.
      assert {:error, :unauthorized} =
               Reviews.delete_review(Scope.for_user(auth_user), review.id)
    end

    test "returns error for unknown id" do
      user = insert_user!()

      assert {:error, :not_found} =
               Reviews.delete_review(Scope.for_user(user), Ecto.UUID.generate())
    end

    test "deletes when scope user matches review owner" do
      {:ok, user} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "owner-#{System.unique_integer([:positive])}",
          "name" => "Owner",
          "email" => "owner@example.test"
        })

      review = review_fixture(%{user_id: user.id})

      assert :ok = Reviews.delete_review(Scope.for_user(user), review.id)
      assert Repo.get(Review, review.id) == nil
    end

    test "refuses when scope user does not match review owner" do
      {:ok, owner} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "owner-#{System.unique_integer([:positive])}",
          "name" => "Owner2",
          "email" => "owner2@example.test"
        })

      {:ok, other} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "other-#{System.unique_integer([:positive])}",
          "name" => "Other",
          "email" => "other@example.test"
        })

      review = review_fixture(%{user_id: owner.id})

      assert {:error, :unauthorized} =
               Reviews.delete_review(Scope.for_user(other), review.id)

      assert Repo.get(Review, review.id)
    end

    test "refuses to delete an anonymous (user_id == nil) review via scope" do
      {:ok, other} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "other-#{System.unique_integer([:positive])}",
          "name" => "Other2",
          "email" => "other2@example.test"
        })

      review = review_fixture()
      assert is_nil(review.user_id)

      assert {:error, :unauthorized} =
               Reviews.delete_review(Scope.for_user(other), review.id)

      assert Repo.get(Review, review.id)
    end
  end

  describe "upsert_review/4 when comments are omitted" do
    setup do
      scope = anon_scope()
      content = "# Plan\n\nStep 1\n\nStep 2\n"

      {:ok, review} =
        Reviews.create_review(scope, [%{"path" => "plan.md", "content" => content}], 1, [], [])

      {:ok, comment} =
        Reviews.create_comment(
          scope,
          review,
          %{
            "start_line" => 3,
            "end_line" => 3,
            "body" => "Expand this",
            "scope" => "line"
          },
          file_path: "plan.md"
        )

      %{scope: scope, review: review, comment: comment, content: content}
    end

    test "stores the line text as the anchor when the comment is created", %{comment: comment} do
      assert comment.anchor == "Step 1"
      refute comment.drifted
    end

    test "leaves comments in place when the file is unchanged", %{
      scope: scope,
      review: review,
      comment: comment,
      content: content
    } do
      assert {:ok, :no_changes, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "plan.md", "content" => content}],
                 "review_round" => 99
               })

      kept = Repo.get!(Crit.Comment, comment.id)
      assert kept.body == "Expand this"
      assert kept.start_line == 3
      assert kept.end_line == 3
      assert Repo.get!(Review, review.id).review_round == 1
    end

    test "follows the commented line when text is inserted above it", %{
      scope: scope,
      review: review,
      comment: comment
    } do
      new = "# Plan\n\nNew line A\nNew line B\nStep 1\n\nStep 2\n"

      assert {:ok, :updated, updated} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "plan.md", "content" => new}],
                 "review_round" => 99
               })

      assert updated.review_round == 2
      kept = Repo.get!(Crit.Comment, comment.id)
      assert kept.start_line == 5
      assert kept.end_line == 5
      assert kept.anchor == "Step 1"
      refute kept.drifted
    end

    test "marks the comment drifted when the anchored text is gone", %{
      scope: scope,
      review: review,
      comment: comment
    } do
      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "plan.md", "content" => "# Plan\n\nSomething else\n"}]
               })

      kept = Repo.get!(Crit.Comment, comment.id)
      assert kept.anchor == "Step 1"
      assert kept.drifted
      assert kept.start_line == 2
      assert kept.end_line == 2
    end

    test "an explicit empty comment list still clears comments", %{
      scope: scope,
      review: review,
      comment: comment
    } do
      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [%{"path" => "plan.md", "content" => "# Plan\n\nrewritten\n"}],
                 "comments" => []
               })

      assert Repo.get(Crit.Comment, comment.id) == nil
    end

    test "a provided comment list is stored as sent", %{
      scope: scope,
      review: review,
      comment: comment
    } do
      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [
                   %{"path" => "plan.md", "content" => "# Plan\n\nNew line A\nStep 1\n"}
                 ],
                 "comments" => [
                   %{
                     "file" => "plan.md",
                     "start_line" => 3,
                     "end_line" => 3,
                     "body" => "still here",
                     "external_id" => "c_local",
                     "scope" => "line"
                   }
                 ]
               })

      assert Repo.get(Crit.Comment, comment.id) == nil
      [stored] = Reviews.list_comments(review.id)
      assert stored.body == "still here"
      assert stored.start_line == 3
      assert stored.end_line == 3
    end

    test "follows a comment that has no file path on a one-file review", %{
      scope: scope,
      review: review
    } do
      {:ok, comment} =
        Reviews.create_comment(scope, review, %{
          "start_line" => 3,
          "end_line" => 3,
          "body" => "no path",
          "scope" => "line"
        })

      assert comment.file_path == nil
      assert comment.anchor == "Step 1"

      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [
                   %{
                     "path" => "plan.md",
                     "content" => "# Plan\n\nNew line A\nNew line B\nStep 1\n\nStep 2\n"
                   }
                 ]
               })

      kept = Repo.get!(Crit.Comment, comment.id)
      assert kept.start_line == 5
      assert kept.anchor == "Step 1"
      refute kept.drifted
    end

    test "follows every line comment on a file from one line map", %{
      scope: scope,
      review: review,
      comment: comment
    } do
      {:ok, second} =
        Reviews.create_comment(
          scope,
          review,
          %{
            "start_line" => 5,
            "end_line" => 5,
            "body" => "And this",
            "scope" => "line"
          },
          file_path: "plan.md"
        )

      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [
                   %{
                     "path" => "plan.md",
                     "content" => "# Plan\n\nNew line A\nNew line B\nStep 1\n\nStep 2\n"
                   }
                 ]
               })

      first = Repo.get!(Crit.Comment, comment.id)
      second = Repo.get!(Crit.Comment, second.id)
      assert first.start_line == 5
      assert second.start_line == 7
      refute first.drifted
      refute second.drifted
    end

    test "keeps a file-level comment where it is", %{scope: scope, review: review} do
      {:ok, file_comment} =
        Reviews.create_comment(
          scope,
          review,
          %{"body" => "whole file", "scope" => "file"},
          file_path: "plan.md"
        )

      assert {:ok, :updated, _} =
               Reviews.upsert_review(scope, review.token, review.delete_token, %{
                 "files" => [
                   %{
                     "path" => "plan.md",
                     "content" => "# Plan\n\nNew line A\nNew line B\nStep 1\n\nStep 2\n"
                   }
                 ]
               })

      kept = Repo.get!(Crit.Comment, file_comment.id)
      assert kept.scope == "file"
      assert kept.body == "whole file"
      refute kept.drifted
    end
  end
end
