defmodule CritWeb.ApiControllerTest do
  use CritWeb.ConnCase

  alias Crit.Accounts.Scope
  alias Crit.Reviews
  alias Crit.Settings

  defp anon_scope, do: Scope.for_visitor("api-test-#{System.unique_integer([:positive])}")

  defp unique_ip(conn) do
    n = System.unique_integer([:positive])
    %{conn | remote_ip: {10, rem(n, 250), rem(div(n, 250), 250), rem(div(n, 62_500), 250)}}
  end

  defp update_share_policy(attrs) do
    setting = Settings.get()

    Settings.update(%{
      "max_document_mb" => Crit.Setting.bytes_to_mb(setting.max_document_bytes),
      "max_comments_per_review" => setting.max_comments_per_review,
      "max_comment_body_kb" => Crit.Setting.bytes_to_kb(setting.max_comment_body_bytes),
      "allowed_comment_policies" =>
        Map.get(attrs, :allowed_comment_policies, setting.allowed_comment_policies),
      "allowed_review_visibilities" =>
        Map.get(attrs, :allowed_review_visibilities, setting.allowed_review_visibilities)
    })
  end

  defp create_review do
    {:ok, review} =
      Reviews.create_review(
        anon_scope(),
        [%{"path" => "test.md", "content" => "# Hello\n\nworld"}],
        0,
        []
      )

    review
  end

  defp review_token(review) do
    review.token
  end

  describe "POST /api/reviews" do
    test "creates a review and returns url + delete_token", %{conn: conn} do
      body = %{content: "# Hello", filename: "test.md", comments: []}
      conn = post(conn, ~p"/api/reviews", body)
      assert %{"url" => url, "delete_token" => token} = json_response(conn, 201)
      assert String.contains?(url, "/r/")
      assert String.length(token) == 21
    end
  end

  describe "GET /api/share-policy" do
    test "returns instance share option allow-lists", %{conn: conn} do
      {:ok, _} =
        update_share_policy(%{
          allowed_comment_policies: ["logged_in_only", "disallowed"],
          allowed_review_visibilities: ["public", "organization"]
        })

      conn = get(conn, ~p"/api/share-policy")

      assert json_response(conn, 200) == %{
               "allowed_comment_policies" => ["logged_in_only", "disallowed"],
               "allowed_review_visibilities" => ["public", "organization"]
             }
    end
  end

  describe "CORS preflight for re-share / pull from localhost" do
    test "OPTIONS /api/reviews/:token returns 204 and allows PUT", %{conn: conn} do
      review = create_review()

      conn =
        conn
        |> put_req_header("origin", "http://localhost:3123")
        |> put_req_header("access-control-request-method", "PUT")
        |> options("/api/reviews/#{review.token}")

      assert conn.status == 204
      methods = get_resp_header(conn, "access-control-allow-methods") |> List.first()
      assert methods =~ "PUT", "preflight must allow PUT for re-share, got #{inspect(methods)}"
      assert get_resp_header(conn, "access-control-allow-origin") == ["http://localhost:3123"]
    end

    test "OPTIONS /api/reviews/:token/comments returns 204 for 127.0.0.1", %{conn: conn} do
      review = create_review()

      conn =
        conn
        |> put_req_header("origin", "http://127.0.0.1:9999")
        |> options("/api/reviews/#{review.token}/comments")

      assert conn.status == 204
      assert get_resp_header(conn, "access-control-allow-origin") == ["http://127.0.0.1:9999"]
    end

    test "non-localhost origin gets NO allow-origin header (the gate holds)", %{conn: conn} do
      review = create_review()

      conn =
        conn
        |> put_req_header("origin", "https://evil.example.com")
        |> put_req_header("access-control-request-method", "PUT")
        |> options("/api/reviews/#{review.token}")

      # Route still resolves (204), but the localhost gate must not reflect CORS
      # headers for a non-loopback origin — broadening allow-methods to PUT must
      # not widen which origins are trusted.
      assert get_resp_header(conn, "access-control-allow-origin") == []
      assert get_resp_header(conn, "access-control-allow-methods") == []
    end
  end

  describe "POST /api/reviews with comments" do
    test "creates a review with seed comments", %{conn: conn} do
      comments = [
        %{start_line: 1, end_line: 1, body: "Nice heading", author_identity: "reviewer1"},
        %{start_line: 3, end_line: 3, body: "Good content", author_identity: "reviewer2"}
      ]

      body = %{content: "# Hello\n\nworld", filename: "test.md", comments: comments}
      conn = post(conn, ~p"/api/reviews", body)
      assert %{"url" => url} = json_response(conn, 201)

      token = url |> String.split("/r/") |> List.last()
      list_conn = get(build_conn(), ~p"/api/reviews/#{token}/comments")
      result = json_response(list_conn, 200)
      assert length(result) == 2
    end

    test "rejects more than 500 comments", %{conn: conn} do
      comments =
        for i <- 1..501, do: %{start_line: i, end_line: i, body: "c", author_identity: "a"}

      body = %{content: "# Hello", filename: "test.md", comments: comments}
      conn = post(conn, ~p"/api/reviews", body)
      assert %{"error" => error} = json_response(conn, 422)
      assert error =~ "Too many comments"
    end

    test "rejects empty content", %{conn: conn} do
      body = %{content: "", filename: "test.md", comments: []}
      conn = post(conn, ~p"/api/reviews", body)
      assert %{"error" => _} = json_response(conn, 422)
    end

    test "rejects missing content", %{conn: conn} do
      body = %{filename: "test.md"}
      conn = post(conn, ~p"/api/reviews", body)
      assert %{"error" => error} = json_response(conn, 422)
      assert error =~ "content is required"
    end
  end

  describe "GET /api/reviews/:token/document" do
    test "returns JSON with files for valid token", %{conn: conn} do
      review = create_review()
      token = review_token(review)
      conn = get(conn, ~p"/api/reviews/#{token}/document")
      result = json_response(conn, 200)
      assert length(result["files"]) == 1
      assert hd(result["files"])["path"] == "test.md"
    end

    test "returns JSON with files for multi-file review", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "a.go", "content" => "pkg a"}, %{"path" => "b.go", "content" => "pkg b"}],
          0,
          []
        )

      conn = get(conn, ~p"/api/reviews/#{review.token}/document")
      result = json_response(conn, 200)
      assert length(result["files"]) == 2
      paths = Enum.map(result["files"], & &1["path"])
      assert "a.go" in paths
      assert "b.go" in paths
    end

    test "echoes visibility (defaults to unlisted)", %{conn: conn} do
      review = create_review()
      conn = get(conn, ~p"/api/reviews/#{review.token}/document")
      assert json_response(conn, 200)["visibility"] == "unlisted"
      # API responses must always carry x-robots-tag (router pipeline) so
      # callers piping to public artifacts have a header signal.
      assert get_resp_header(conn, "x-robots-tag") == ["noindex"]
    end

    test "reflects :public visibility once promoted", %{conn: conn} do
      {:ok, user} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "doc-vis-#{System.unique_integer([:positive])}",
          "email" => "doc-vis-#{System.unique_integer([:positive])}@example.com",
          "name" => "Doc Vis"
        })

      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(user),
          [%{"path" => "p.md", "content" => "x"}],
          0,
          []
        )

      {:ok, _} = Reviews.make_public(Scope.for_user(user), review.id)

      conn = get(conn, ~p"/api/reviews/#{review.token}/document")
      assert json_response(conn, 200)["visibility"] == "public"
    end

    test "returns 404 for unknown token", %{conn: conn} do
      conn = get(conn, ~p"/api/reviews/nonexistent_token/document")
      assert json_response(conn, 404)
    end
  end

  describe "GET /api/reviews/:token/comments" do
    test "returns empty list when no comments", %{conn: conn} do
      review = create_review()
      token = review_token(review)
      conn = get(conn, ~p"/api/reviews/#{token}/comments")
      assert json_response(conn, 200) == []
    end

    test "returns 404 for unknown token", %{conn: conn} do
      conn = get(conn, ~p"/api/reviews/nonexistent_token/comments")
      assert json_response(conn, 404)
    end
  end

  describe "GET /api/export/:token/review" do
    test "returns markdown export for valid token", %{conn: conn} do
      review = create_review()
      token = review_token(review)
      conn = get(conn, ~p"/api/export/#{token}/review")
      assert response(conn, 200)
      assert response_content_type(conn, :markdown)
      assert get_resp_header(conn, "content-disposition") |> List.first() =~ "review.md"
    end

    test "returns file headers for multi-file review", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "x.go", "content" => "pkg x"}, %{"path" => "y.go", "content" => "pkg y"}],
          0,
          []
        )

      conn = get(conn, ~p"/api/export/#{review.token}/review")
      body = response(conn, 200)
      assert body =~ "## x.go"
      assert body =~ "## y.go"
    end

    test "prefixes the markdown body with a visibility comment", %{conn: conn} do
      review = create_review()
      conn = get(conn, ~p"/api/export/#{review.token}/review")
      body = response(conn, 200)
      assert body =~ ~r/<!-- crit-visibility: unlisted -->/
      assert get_resp_header(conn, "x-robots-tag") == ["noindex"]
    end

    test "marks public reviews as such in the prefix", %{conn: conn} do
      {:ok, user} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "exp-vis-#{System.unique_integer([:positive])}",
          "email" => "exp-vis-#{System.unique_integer([:positive])}@example.com",
          "name" => "Exp Vis"
        })

      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(user),
          [%{"path" => "p.md", "content" => "x"}],
          0,
          []
        )

      {:ok, _} = Reviews.make_public(Scope.for_user(user), review.id)

      conn = get(conn, ~p"/api/export/#{review.token}/review")
      assert response(conn, 200) =~ ~r/<!-- crit-visibility: public -->/
    end

    test "returns 404 for unknown token", %{conn: conn} do
      conn = get(conn, ~p"/api/export/nonexistent_token/review")
      assert json_response(conn, 404)
    end
  end

  describe "GET /api/export/:token/comments" do
    test "returns review file compatible shape with top-level fields", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# Plan"}],
          1,
          [
            %{
              "file" => "plan.md",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "fix this",
              "external_id" => "c1"
            }
          ],
          []
        )

      conn = get(conn, ~p"/api/export/#{review.token}/comments")
      body = json_response(conn, 200)

      # Top-level review file fields
      assert body["review_round"] == 1
      assert body["visibility"] == "unlisted"
      assert body["share_url"] =~ review.token
      refute Map.has_key?(body, "delete_token")
      assert body["updated_at"]

      # Comment shape uses "author" not "author_display_name"
      [comment] = body["files"]["plan.md"]["comments"]
      assert comment["id"]
      assert comment["body"] == "fix this"
      assert comment["external_id"] == "c1"
      assert comment["start_line"] == 1
      assert comment["end_line"] == 1
      assert comment["created_at"]
      assert comment["updated_at"]
      assert Map.has_key?(comment, "author")
      refute Map.has_key?(comment, "author_display_name")
      refute Map.has_key?(comment, "author_identity")
      refute Map.has_key?(comment, "file_path")
    end

    test "includes dom_anchor so CLI fetch can round-trip preview anchors", %{conn: conn} do
      anchor = %{"pathname" => "/preview-content", "css_selector" => "body > main > h1"}

      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "index.html", "content" => "<h1>hi</h1>"}],
          1,
          [
            %{
              "file" => "index.html",
              "start_line" => 1,
              "end_line" => 1,
              "body" => "anchored",
              "external_id" => "c1",
              "dom_anchor" => anchor
            }
          ],
          []
        )

      conn = get(conn, ~p"/api/export/#{review.token}/comments")
      body = json_response(conn, 200)

      [comment] = body["files"]["index.html"]["comments"]
      assert comment["dom_anchor"] == anchor
    end

    test "returns 404 for unknown token", %{conn: conn} do
      conn = get(conn, ~p"/api/export/nonexistent_token/comments")
      assert json_response(conn, 404)
    end

    test "includes replies, author, and resolved status", %{conn: conn} do
      # Create a review with a resolved comment that has replies and author info
      payload = %{
        "files" => [
          %{"path" => "main.go", "content" => "package main\n\nfunc main() {}"}
        ],
        "comments" => [
          %{
            "file" => "main.go",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "add copyright header",
            "author_display_name" => "Alice",
            "author_identity" => "alice-123",
            "resolved" => true,
            "resolved_round" => 2,
            "replies" => [
              %{
                "body" => "done, added MIT license",
                "author_display_name" => "Bob",
                "author_identity" => "bob-456"
              },
              %{
                "body" => "looks good now",
                "author_display_name" => "Alice",
                "author_identity" => "alice-123"
              }
            ]
          },
          %{
            "file" => "main.go",
            "start_line" => 3,
            "end_line" => 3,
            "body" => "needs error handling",
            "author_display_name" => "Alice",
            "author_identity" => "alice-123",
            "resolved" => false
          }
        ]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      export_conn = get(build_conn(), ~p"/api/export/#{token}/comments")
      result = json_response(export_conn, 200)

      # Top-level fields present
      assert result["review_round"]
      assert result["share_url"] =~ token
      refute Map.has_key?(result, "delete_token")

      assert Map.has_key?(result["files"], "main.go")
      comments = result["files"]["main.go"]["comments"]
      assert length(comments) == 2

      # First comment: resolved with replies and author (export uses "author" key)
      resolved_comment = Enum.find(comments, &(&1["body"] == "add copyright header"))
      assert resolved_comment["resolved"] == true
      assert resolved_comment["resolved_round"] == 2
      assert resolved_comment["author"] == "Alice"
      assert resolved_comment["start_line"] == 1
      assert resolved_comment["end_line"] == 1
      refute Map.has_key?(resolved_comment, "author_display_name")
      refute Map.has_key?(resolved_comment, "author_identity")

      # Replies use "author" key
      replies = resolved_comment["replies"]
      assert length(replies) == 2
      assert Enum.at(replies, 0)["body"] == "done, added MIT license"
      assert Enum.at(replies, 0)["author"] == "Bob"
      assert Enum.at(replies, 1)["body"] == "looks good now"
      assert Enum.at(replies, 1)["author"] == "Alice"
      refute Map.has_key?(Enum.at(replies, 0), "author_display_name")

      # Second comment: unresolved, no replies
      unresolved_comment = Enum.find(comments, &(&1["body"] == "needs error handling"))
      assert unresolved_comment["resolved"] == false
      assert unresolved_comment["resolved_round"] == nil
      assert unresolved_comment["author"] == "Alice"
      assert unresolved_comment["replies"] == []
    end
  end

  describe "POST /api/reviews with cli_args" do
    test "ignores an arbitrary client-supplied title", %{conn: conn} do
      payload = %{
        "files" => [%{"path" => "plan.md", "content" => "# Plan"}],
        "title" => "client-controlled.html"
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      assert Reviews.get_by_token(token).title == nil
    end

    test "stores cli_args through multi-file create", %{conn: conn} do
      payload = %{
        "files" => [%{"path" => "plan.md", "content" => "# Plan"}],
        "review_round" => 1,
        "cli_args" => ["plan.md", "design.md"]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      review = Reviews.get_by_token(token)
      assert review.cli_args == ["plan.md", "design.md"]
    end

    test "stores cli_args through single-file create", %{conn: conn} do
      payload = %{
        "content" => "# Plan",
        "filename" => "plan.md",
        "cli_args" => ["plan.md"]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      review = Reviews.get_by_token(token)
      assert review.cli_args == ["plan.md"]
    end

    test "defaults cli_args to empty list when not provided", %{conn: conn} do
      payload = %{
        "files" => [%{"path" => "plan.md", "content" => "# Plan"}]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      review = Reviews.get_by_token(token)
      assert review.cli_args == []
    end
  end

  describe "PUT /api/reviews/:token with cli_args" do
    test "updates cli_args on content change", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# v1"}],
          1,
          [],
          []
        )

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "plan.md", content: "# v2"}],
          comments: [],
          review_round: 1,
          cli_args: ["plan.md"]
        })

      assert %{"changed" => true} = json_response(conn, 200)

      updated = Reviews.get_by_token(review.token)
      assert updated.cli_args == ["plan.md"]
    end

    test "updates cli_args even when content unchanged", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "same"}],
          1,
          [],
          []
        )

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "plan.md", content: "same"}],
          comments: [],
          review_round: 1,
          cli_args: ["plan.md"]
        })

      assert %{"changed" => false} = json_response(conn, 200)

      updated = Reviews.get_by_token(review.token)
      assert updated.cli_args == ["plan.md"]
    end
  end

  describe "repo_name via API" do
    # Each test gets its own IP so the shared write rate limit does not trip.
    setup %{conn: conn}, do: %{conn: unique_ip(conn)}

    defp create_token(conn, payload) do
      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      url |> String.split("/") |> List.last()
    end

    defp share_with_repo(repo_name) do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# v1"}],
          1,
          [],
          [],
          repo_name: repo_name
        )

      review
    end

    defp put_review(conn, review, attrs) do
      conn
      |> put_req_header("content-type", "application/json")
      |> put(
        "/api/reviews/#{review.token}",
        Map.merge(%{delete_token: review.delete_token, comments: []}, attrs)
      )
    end

    test "stores repo_name through multi-file create", %{conn: conn} do
      token =
        create_token(conn, %{
          "files" => [%{"path" => "plan.md", "content" => "# Plan"}],
          "repo_name" => "crit-web"
        })

      assert Reviews.get_by_token(token).repo_name == "crit-web"
    end

    test "stores repo_name through single-file create", %{conn: conn} do
      token =
        create_token(conn, %{
          "content" => "# Plan",
          "filename" => "plan.md",
          "repo_name" => "crit-web"
        })

      assert Reviews.get_by_token(token).repo_name == "crit-web"
    end

    test "an older CLI that sends no repo_name still creates the review", %{conn: conn} do
      token =
        create_token(conn, %{"files" => [%{"path" => "plan.md", "content" => "# Plan"}]})

      assert Reviews.get_by_token(token).repo_name == nil
    end

    test "a blank repo_name is stored as nil", %{conn: conn} do
      token =
        create_token(conn, %{
          "files" => [%{"path" => "plan.md", "content" => "# Plan"}],
          "repo_name" => "   "
        })

      assert Reviews.get_by_token(token).repo_name == nil
    end

    # repo_name is a display hint: a value the server does not store is
    # dropped and the share still succeeds. Each value here would otherwise
    # reach Postgres and fail there (NUL, over 255 codepoints) or show a
    # misleading header (control and bidi characters).
    for {label, bad} <- [
          {"over 255 characters", String.duplicate("a", 256)},
          {"over 255 codepoints in 200 graphemes", String.duplicate("e\u0301", 200)},
          {"a NUL byte", "crit\u0000web"},
          {"a newline", "crit\nweb"},
          {"a bidi override", "crit\u202Eweb"},
          {"a number", 123},
          {"a list", ["crit-web"]}
        ] do
      @bad bad
      test "drops a repo_name with #{label} on create", %{conn: conn} do
        token =
          create_token(conn, %{
            "files" => [%{"path" => "plan.md", "content" => "# Plan"}],
            "repo_name" => @bad
          })

        assert Reviews.get_by_token(token).repo_name == nil
      end

      test "re-share with a repo_name with #{label} keeps the stored one", %{conn: conn} do
        review = share_with_repo("crit-web")

        conn =
          put_review(conn, review, %{
            files: [%{path: "plan.md", content: "# v2"}],
            repo_name: @bad
          })

        assert %{"changed" => true} = json_response(conn, 200)
        assert Reviews.get_by_token(review.token).repo_name == "crit-web"
      end
    end

    test "keeps a repo_name of exactly 255 codepoints", %{conn: conn} do
      name = String.duplicate("\u00E9", 255)

      token =
        create_token(conn, %{
          "files" => [%{"path" => "plan.md", "content" => "# Plan"}],
          "repo_name" => name
        })

      assert Reviews.get_by_token(token).repo_name == name
    end

    test "re-share with new content changes repo_name", %{conn: conn} do
      review = share_with_repo("old-name")

      conn =
        put_review(conn, review, %{
          files: [%{path: "plan.md", content: "# v2"}],
          repo_name: "new-name"
        })

      assert %{"changed" => true} = json_response(conn, 200)
      assert Reviews.get_by_token(review.token).repo_name == "new-name"
    end

    test "re-share with the same content changes repo_name", %{conn: conn} do
      review = share_with_repo("old-name")

      conn =
        put_review(conn, review, %{
          files: [%{path: "plan.md", content: "# v1"}],
          repo_name: "new-name"
        })

      assert %{"changed" => false} = json_response(conn, 200)
      assert Reviews.get_by_token(review.token).repo_name == "new-name"
    end

    test "re-share from an older CLI keeps the stored repo_name", %{conn: conn} do
      review = share_with_repo("crit-web")

      conn = put_review(conn, review, %{files: [%{path: "plan.md", content: "# v2"}]})

      assert %{"changed" => true} = json_response(conn, 200)
      assert Reviews.get_by_token(review.token).repo_name == "crit-web"
    end

    test "re-share with a blank repo_name clears it", %{conn: conn} do
      review = share_with_repo("crit-web")

      conn =
        put_review(conn, review, %{files: [%{path: "plan.md", content: "# v1"}], repo_name: ""})

      assert json_response(conn, 200)
      assert Reviews.get_by_token(review.token).repo_name == nil
    end

    test "re-share with a null repo_name clears it", %{conn: conn} do
      review = share_with_repo("crit-web")

      conn =
        put_review(conn, review, %{files: [%{path: "plan.md", content: "# v1"}], repo_name: nil})

      assert json_response(conn, 200)
      assert Reviews.get_by_token(review.token).repo_name == nil
    end

    test "re-share with invalid cli_args returns 422, not 500", %{conn: conn} do
      review = share_with_repo("crit-web")

      conn =
        put_review(conn, review, %{
          files: [%{path: "plan.md", content: "# v2"}],
          cli_args: List.duplicate("x", 65)
        })

      assert %{"details" => %{"cli_args" => [_]}} = json_response(conn, 422)
      updated = Reviews.get_by_token(review.token)
      assert updated.repo_name == "crit-web"
      assert updated.review_round == review.review_round
    end
  end

  describe "POST /api/reviews multi-file" do
    test "creates a multi-file review", %{conn: conn} do
      payload = %{
        "files" => [
          %{"path" => "main.go", "content" => "package main"},
          %{"path" => "util.go", "content" => "package util"}
        ],
        "review_round" => 1,
        "comments" => [
          %{"file" => "main.go", "start_line" => 1, "end_line" => 1, "body" => "fix this"}
        ]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url, "delete_token" => _} = json_response(conn, 201)
      assert url =~ "/r/"
    end

    test "rejects files with no content", %{conn: conn} do
      payload = %{
        "files" => [%{"path" => "main.go"}]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert json_response(conn, 422)
    end

    test "rejects empty files array", %{conn: conn} do
      payload = %{"files" => []}

      conn = post(conn, ~p"/api/reviews", payload)
      assert json_response(conn, 422)
    end

    test "single-file content path still works (backward compat)", %{conn: conn} do
      payload = %{
        "content" => "# Hello",
        "filename" => "test.md",
        "comments" => []
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      assert url =~ "/r/"
    end

    test "rejects more than 200 files", %{conn: conn} do
      files = for i <- 1..201, do: %{"path" => "file_#{i}.go", "content" => "pkg"}

      payload = %{"files" => files}
      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"error" => error} = json_response(conn, 422)
      assert error =~ "Too many files"
    end

    test "returns 422 when total file size exceeds 10 MB", %{conn: conn} do
      big = String.duplicate("x", 5_500_000)

      payload = %{
        "files" => [
          %{"path" => "a.go", "content" => big},
          %{"path" => "b.go", "content" => big}
        ]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"error" => error} = json_response(conn, 422)
      assert error =~ "10 MB"
    end

    test "creates multi-file review with comments that have file paths", %{conn: conn} do
      payload = %{
        "files" => [
          %{"path" => "main.go", "content" => "package main"},
          %{"path" => "util.go", "content" => "package util"}
        ],
        "comments" => [
          %{"file" => "main.go", "start_line" => 1, "end_line" => 1, "body" => "fix"},
          %{"file" => "util.go", "start_line" => 1, "end_line" => 1, "body" => "ok"}
        ]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      # Verify comments are created via the export endpoint which groups by file
      export_conn = get(build_conn(), ~p"/api/export/#{token}/comments")
      result = json_response(export_conn, 200)
      assert Map.has_key?(result["files"], "main.go")
      assert Map.has_key?(result["files"], "util.go")
      assert length(result["files"]["main.go"]["comments"]) == 1
      assert length(result["files"]["util.go"]["comments"]) == 1
    end
  end

  describe "multi-file review lifecycle" do
    test "create, export comments, export review, document, delete", %{conn: conn} do
      # Create
      payload = %{
        "files" => [
          %{"path" => "main.go", "content" => "package main\n\nfunc main() {}"},
          %{"path" => "util.go", "content" => "package util\n\nfunc Helper() {}"}
        ],
        "review_round" => 1,
        "comments" => [
          %{"file" => "main.go", "start_line" => 1, "end_line" => 1, "body" => "add copyright"}
        ]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url, "delete_token" => dt} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      # Export comments — grouped by file
      conn = get(build_conn(), ~p"/api/export/#{token}/comments")
      result = json_response(conn, 200)
      assert Map.has_key?(result["files"], "main.go")
      assert Map.has_key?(result["files"], "util.go")
      assert length(result["files"]["main.go"]["comments"]) == 1
      assert result["files"]["util.go"]["comments"] == []

      # Export review — markdown with file headers
      conn = get(build_conn(), ~p"/api/export/#{token}/review")
      body = response(conn, 200)
      assert body =~ "## main.go"
      assert body =~ "## util.go"
      assert body =~ "REVIEW COMMENT"

      # Document endpoint — returns files JSON
      conn = get(build_conn(), ~p"/api/reviews/#{token}/document")
      result = json_response(conn, 200)
      assert length(result["files"]) == 2

      # Delete
      conn = delete(build_conn(), ~p"/api/reviews", %{"delete_token" => dt})
      assert response(conn, 204)
    end

    test "creates a review with removed (orphaned) files", %{conn: conn} do
      payload = %{
        "files" => [
          %{"path" => "active.go", "content" => "package main"},
          %{
            "path" => "removed.md",
            "content" => "",
            "status" => "removed"
          }
        ],
        "review_round" => 2,
        "comments" => [
          %{
            "file" => "removed.md",
            "start_line" => 1,
            "end_line" => 1,
            "body" => "this was here before"
          }
        ]
      }

      conn = post(conn, ~p"/api/reviews", payload)
      assert %{"url" => url} = json_response(conn, 201)
      token = url |> String.split("/") |> List.last()

      # Document endpoint includes status for all files
      conn = get(build_conn(), ~p"/api/reviews/#{token}/document")
      result = json_response(conn, 200)
      assert length(result["files"]) == 2

      removed_file = Enum.find(result["files"], &(&1["path"] == "removed.md"))
      active_file = Enum.find(result["files"], &(&1["path"] == "active.go"))

      assert removed_file["status"] == "removed"
      assert removed_file["content"] == ""

      assert active_file["status"] == "modified"
    end
  end

  describe "PUT /api/reviews/:token" do
    test "updates review content and returns new round", %{conn: conn} do
      {:ok, review} =
        Crit.Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# v1"}],
          1,
          [],
          []
        )

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "plan.md", content: "# v2"}],
          comments: [],
          review_round: 1
        })

      assert %{"changed" => true, "review_round" => round, "url" => url} =
               json_response(conn, 200)

      assert round == review.review_round + 1
      assert url =~ review.token
    end

    test "returns changed: false when content is identical", %{conn: conn} do
      {:ok, review} =
        Crit.Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "same"}],
          1,
          [],
          []
        )

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "plan.md", content: "same"}],
          comments: [],
          review_round: 1
        })

      assert %{"changed" => false} = json_response(conn, 200)
    end

    test "keeps comments when comments is omitted and follows inserted lines", %{conn: conn} do
      scope = anon_scope()

      {:ok, review} =
        Reviews.create_review(
          scope,
          [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\n\nStep 2\n"}],
          1,
          [],
          []
        )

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

      conn =
        conn
        |> unique_ip()
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [
            %{path: "plan.md", content: "# Plan\n\nNew line A\nNew line B\nStep 1\n\nStep 2\n"}
          ],
          review_round: 9
        })

      assert %{"changed" => true, "review_round" => 2} = json_response(conn, 200)

      kept = Crit.Repo.get!(Crit.Comment, comment.id)
      assert kept.start_line == 5
      assert kept.anchor == "Step 1"
      refute kept.drifted
    end

    test "returns 401 with wrong delete_token", %{conn: conn} do
      {:ok, review} =
        Crit.Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# v1"}],
          1,
          [],
          []
        )

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: "wrong",
          files: [],
          comments: [],
          review_round: 1
        })

      assert conn.status == 401
    end

    test "returns 404 for unknown token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/doesnotexist", %{
          delete_token: "tok",
          files: [],
          comments: [],
          review_round: 1
        })

      assert conn.status == 404
    end

    test "re-share after crit fetch keeps a web comment by web_id", %{conn: conn} do
      {:ok, sharer} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "reshare-#{System.unique_integer([:positive])}",
          "email" => "reshare-#{System.unique_integer([:positive])}@example.com",
          "name" => "Sharer"
        })

      {:ok, {plaintext, _}} = Crit.Accounts.create_token(sharer, "test")
      reviewer = Crit.AccountsFixtures.oauth_user_fixture(%{name: "Reviewer"})
      files = [%{"path" => "plan.md", "content" => "# v1\n\nline"}]
      {:ok, review} = Reviews.create_review(Scope.for_user(sharer), files, 1, [], [])

      {:ok, web} =
        Reviews.create_comment(Scope.for_user(reviewer), review, %{
          "start_line" => 3,
          "end_line" => 3,
          "body" => "reviewer note",
          "scope" => "line"
        })

      conn =
        conn
        |> unique_ip()
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: files,
          comments: [
            %{
              external_id: "web-1",
              web_id: web.id,
              user_id: reviewer.id,
              file: "plan.md",
              start_line: 3,
              end_line: 3,
              body: "reviewer note",
              resolved: true
            }
          ]
        })

      assert json_response(conn, 200)
      assert [kept] = Reviews.list_comments(review)
      assert kept.id == web.id
      assert kept.user_id == reviewer.id
      assert kept.resolved
    end
  end

  describe "comment_policy via API" do
    defp owner_with_token do
      {:ok, user} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "api-cp-#{System.unique_integer([:positive])}",
          "email" => "api-cp-#{System.unique_integer([:positive])}@example.com",
          "name" => "API CP"
        })

      {:ok, {plaintext, _record}} = Crit.Accounts.create_token(user, "test")
      {user, plaintext}
    end

    test "document endpoint echoes comment_policy (defaults to open)", %{conn: conn} do
      review = create_review()
      conn = get(conn, ~p"/api/reviews/#{review.token}/document")
      assert json_response(conn, 200)["comment_policy"] == "open"
    end

    test "document endpoint reflects updated comment_policy", %{conn: conn} do
      {user, _token} = owner_with_token()

      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(user),
          [%{"path" => "p.md", "content" => "x"}],
          0,
          []
        )

      {:ok, _} =
        Reviews.update_review(Scope.for_user(user), review.id, %{comment_policy: :disallowed})

      conn = get(conn, ~p"/api/reviews/#{review.token}/document")
      assert json_response(conn, 200)["comment_policy"] == "disallowed"
    end

    test "export endpoint prefixes the markdown with a comment-policy marker", %{conn: conn} do
      review = create_review()
      conn = get(conn, ~p"/api/export/#{review.token}/review")
      body = response(conn, 200)
      assert body =~ ~r/<!-- crit-comment-policy: open -->/
    end

    test "owner can set comment_policy when updating a review via PUT", %{conn: conn} do
      {user, plaintext} = owner_with_token()

      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(user),
          [%{"path" => "p.md", "content" => "x"}],
          1,
          []
        )

      conn =
        conn
        |> unique_ip()
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "p.md", content: "y"}],
          comments: [],
          review_round: 1,
          comment_policy: "logged_in_only"
        })

      assert json_response(conn, 200)["comment_policy"] == "logged_in_only"
      assert Reviews.get_by_token(review.token).comment_policy == :logged_in_only
    end

    test "owner PUT rejects invalid comment_policy", %{conn: conn} do
      {user, plaintext} = owner_with_token()

      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(user),
          [%{"path" => "p.md", "content" => "x"}],
          1,
          []
        )

      conn =
        conn
        |> unique_ip()
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "p.md", content: "y"}],
          comments: [],
          review_round: 1,
          comment_policy: "invalid"
        })

      assert json_response(conn, 422)["error"] =~ "Invalid comment policy"
    end

    test "owner PUT rejects disabled comment_policy before mutating review content", %{conn: conn} do
      {user, plaintext} = owner_with_token()
      {:ok, _} = update_share_policy(%{allowed_comment_policies: ["open", "logged_in_only"]})

      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(user),
          [%{"path" => "p.md", "content" => "x"}],
          1,
          []
        )

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "p.md", content: "y"}],
          comments: [],
          review_round: 1,
          comment_policy: "disallowed"
        })

      assert json_response(conn, 422)["error"] =~ "Comment mode"

      persisted = Reviews.get_by_token(review.token)
      assert persisted.review_round == review.review_round
      assert persisted.comment_policy == :open

      conn = get(build_conn(), ~p"/api/reviews/#{review.token}/document")
      assert %{"files" => [%{"content" => "x"}]} = json_response(conn, 200)
    end

    test "non-owner cannot set comment_policy via PUT (field silently ignored)", %{conn: conn} do
      review = create_review()

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put("/api/reviews/#{review.token}", %{
          delete_token: review.delete_token,
          files: [%{path: "test.md", content: "y"}],
          comments: [],
          review_round: 0,
          comment_policy: "disallowed"
        })

      assert conn.status == 200
      assert Reviews.get_by_token(review.token).comment_policy == :open
    end

    test "owner can set comment_policy on POST /api/reviews", %{conn: conn} do
      {_user, plaintext} = owner_with_token()

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: [],
          comment_policy: "logged_in_only"
        })

      body = json_response(conn, 201)
      assert body["comment_policy"] == "logged_in_only"

      token = body["url"] |> String.split("/r/") |> List.last()
      assert Reviews.get_by_token(token).comment_policy == :logged_in_only
    end

    test "anonymous POST /api/reviews can set an allowed comment_policy at creation", %{
      conn: conn
    } do
      conn =
        conn
        |> unique_ip()
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: [],
          comment_policy: "disallowed"
        })

      body = json_response(conn, 201)
      assert body["comment_policy"] == "disallowed"
      token = body["url"] |> String.split("/r/") |> List.last()
      assert Reviews.get_by_token(token).comment_policy == :disallowed
    end

    test "POST /api/reviews rejects a comment_policy disabled by instance policy", %{conn: conn} do
      {:ok, _} = update_share_policy(%{allowed_comment_policies: ["open", "logged_in_only"]})

      conn =
        conn
        |> unique_ip()
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: [],
          comment_policy: "disallowed"
        })

      assert json_response(conn, 422)["error"] =~ "Comment mode"
    end

    test "POST /api/reviews defaults to the first allowed comment_policy when open is disabled",
         %{
           conn: conn
         } do
      {:ok, _} =
        update_share_policy(%{allowed_comment_policies: ["logged_in_only", "disallowed"]})

      conn =
        conn
        |> unique_ip()
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: []
        })

      body = json_response(conn, 201)
      assert body["comment_policy"] == "logged_in_only"
      token = body["url"] |> String.split("/r/") |> List.last()
      assert Reviews.get_by_token(token).comment_policy == :logged_in_only
    end

    test "POST /api/reviews rejects visibility disabled by instance policy", %{conn: conn} do
      {:ok, _} = update_share_policy(%{allowed_review_visibilities: ["unlisted"]})

      conn =
        conn
        |> unique_ip()
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: [],
          visibility: "public"
        })

      assert json_response(conn, 422)["error"] =~ "visibility"
    end

    test "POST /api/reviews defaults to public when unlisted is disabled", %{conn: conn} do
      {:ok, _} = update_share_policy(%{allowed_review_visibilities: ["public"]})

      conn =
        conn
        |> unique_ip()
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: []
        })

      body = json_response(conn, 201)
      token = body["url"] |> String.split("/r/") |> List.last()
      assert Reviews.get_by_token(token).visibility == :public
    end

    test "POST /api/reviews rejects personal share when only organization visibility is allowed",
         %{conn: conn} do
      {:ok, _} = update_share_policy(%{allowed_review_visibilities: ["organization"]})

      conn =
        conn
        |> unique_ip()
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          comments: []
        })

      assert json_response(conn, 422)["error"] =~ "visibility"
    end
  end

  describe "org-scoped review access via API" do
    setup do
      {:ok, admin} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "org-api-admin-#{System.unique_integer([:positive])}",
          "email" => "org-admin-#{System.unique_integer([:positive])}@example.com",
          "name" => "Org Admin"
        })

      scope = Scope.for_user(admin)

      {:ok, org} =
        Crit.Organizations.create_organization(scope, %{
          "name" => "API Org",
          "slug" => "api-org-#{System.unique_integer([:positive])}"
        })

      {:ok, review} =
        Reviews.create_review(
          scope,
          [%{"path" => "org.md", "content" => "# Org doc"}],
          0,
          [],
          [],
          org: org.slug,
          visibility: :organization
        )

      review = Reviews.get_by_token(review.token)

      %{review: review, admin: admin, org: org}
    end

    test "document returns 404 for org review when requester is not a member", %{
      conn: conn,
      review: review
    } do
      conn = get(conn, ~p"/api/reviews/#{review.token}/document")
      assert json_response(conn, 404)
    end

    test "comments_list returns 404 for org review when requester is not a member", %{
      conn: conn,
      review: review
    } do
      conn = get(conn, ~p"/api/reviews/#{review.token}/comments")
      assert json_response(conn, 404)
    end

    test "export_review returns 404 for org review when requester is not a member", %{
      conn: conn,
      review: review
    } do
      conn = get(conn, ~p"/api/export/#{review.token}/review")
      assert json_response(conn, 404)
    end

    test "export_comments returns 404 for org review when requester is not a member", %{
      conn: conn,
      review: review
    } do
      conn = get(conn, ~p"/api/export/#{review.token}/comments")
      assert json_response(conn, 404)
    end

    test "document succeeds for org member with bearer token", %{
      conn: conn,
      review: review,
      admin: admin
    } do
      {:ok, {plaintext, _}} = Crit.Accounts.create_token(admin, "test")

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> get(~p"/api/reviews/#{review.token}/document")

      assert json_response(conn, 200)["files"]
    end

    test "create returns 404 when org slug does not exist", %{conn: conn, admin: admin} do
      {:ok, {plaintext, _}} = Crit.Accounts.create_token(admin, "test")

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          org: "nonexistent-org"
        })

      assert json_response(conn, 404)["error"] =~ "not found"
    end

    test "create returns 403 when user is not a member of the org", %{conn: conn, org: org} do
      {:ok, outsider} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "outsider-#{System.unique_integer([:positive])}",
          "email" => "outsider-#{System.unique_integer([:positive])}@example.com",
          "name" => "Outsider"
        })

      {:ok, {plaintext, _}} = Crit.Accounts.create_token(outsider, "test")

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          org: org.slug
        })

      assert json_response(conn, 403)["error"] =~ "not a member"
    end

    test "create returns 422 when organization visibility is disabled", %{
      conn: conn,
      admin: admin,
      org: org
    } do
      {:ok, _} = update_share_policy(%{allowed_review_visibilities: ["unlisted", "public"]})
      {:ok, {plaintext, _}} = Crit.Accounts.create_token(admin, "test")

      conn =
        conn
        |> unique_ip()
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> post(~p"/api/reviews", %{
          files: [%{path: "a.md", content: "x"}],
          org: org.slug
        })

      assert json_response(conn, 422)["error"] =~ "visibility"
    end
  end

  describe "DELETE /api/reviews" do
    test "deletes review with valid delete_token", %{conn: conn} do
      review = create_review()
      conn = delete(conn, ~p"/api/reviews", %{delete_token: review.delete_token})
      assert response(conn, 204) == ""
    end

    test "returns 404 for unknown delete_token", %{conn: conn} do
      conn = delete(conn, ~p"/api/reviews", %{delete_token: "unknowntoken1234567890x"})
      assert json_response(conn, 404)
    end

    test "returns 400 for missing delete_token", %{conn: conn} do
      conn = delete(conn, ~p"/api/reviews", %{})
      assert json_response(conn, 400)
    end
  end
end
