defmodule CritWeb.ReviewLiveTest do
  use CritWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Crit.ReviewsFixtures

  alias Crit.Accounts.Scope
  alias Crit.Reviews

  defp anon_scope(identity \\ nil, display_name \\ nil) do
    Scope.for_visitor(identity || "rl-test-#{System.unique_integer([:positive])}", display_name)
  end

  setup do
    Application.put_env(:crit, :selfhosted, false)
    on_exit(fn -> Application.delete_env(:crit, :selfhosted) end)
    review = review_fixture()
    %{review: review}
  end

  describe "mount" do
    test "renders review page with file path", %{conn: conn, review: review} do
      {:ok, _view, html} = live(conn, ~p"/r/#{review.token}")
      assert html =~ hd(review.files).file_path
    end

    test "renders 404 for invalid token", %{conn: conn} do
      assert_error_sent 404, fn -> live(conn, ~p"/r/nonexistent-token") end
    end

    test "sets page title to first file path", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      assert page_title(view) == hd(review.files).file_path
    end

    test "has no repo name chip when the share sent none", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      refute has_element?(view, "#repoContext")
    end

    test "shows the repo name in the header and tab title", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# Plan"}],
          0,
          [],
          [],
          repo_name: "crit-web"
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      assert has_element?(view, "#repoContext .header-repo-name", "crit-web")
      assert page_title(view) == "crit-web · Crit — plan.md"
    end

    test "renders noindex + no-referrer meta for an unlisted review", %{
      conn: conn,
      review: review
    } do
      {:ok, _view, html} = live(conn, ~p"/r/#{review.token}")
      assert html =~ ~s(name="robots" content="noindex, nofollow")
      assert html =~ ~s(name="referrer" content="no-referrer")
    end

    test "files review renders #crit-main-layout, not #crit-preview-layout", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      assert has_element?(view, "#crit-main-layout")
      refute has_element?(view, "#crit-preview-layout")
    end
  end

  describe "preview mount" do
    setup do
      review =
        review_fixture(
          files: [%{"path" => "index.html", "content" => "<h1>Hi</h1>"}],
          review_type: :preview
        )

      %{preview_review: review}
    end

    test "renders #crit-preview-layout PreviewMode container, not #crit-main-layout", %{
      conn: conn,
      preview_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      assert has_element?(view, ~s(#crit-preview-layout[phx-hook="PreviewMode"]))
      assert has_element?(view, ~s(#crit-preview-layout[data-token="#{review.token}"]))
      refute has_element?(view, "#crit-main-layout")
    end

    test "init push_event carries review_type \"preview\"", %{conn: conn, preview_review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      assert_push_event view, "init", %{review_type: "preview"}
    end

    test "sets page title to the original preview path", %{conn: conn} do
      review =
        review_fixture(
          files: [%{"path" => "index.html", "content" => "<h1>Hi</h1>"}],
          review_type: :preview,
          cli_args: ["preview", "artifacts/reports/checkout.html"]
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      assert page_title(view) =~ "artifacts/reports/checkout.html"
    end
  end

  describe "mount with multi-file review" do
    test "sets page title to first file path", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [
            %{"path" => "main.go", "content" => "pkg main"},
            %{"path" => "util.go", "content" => "pkg util"}
          ],
          0,
          []
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      assert page_title(view) =~ "main.go"
    end

    test "init push_event includes generated flag for each file", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [
            %{"path" => "schema.pb.go", "content" => "auto", "generated" => true},
            %{"path" => "main.go", "content" => "pkg main"}
          ],
          0,
          []
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      assert_push_event view, "init", %{files: files}

      by_path = Map.new(files, &{&1.path, &1})
      assert by_path["schema.pb.go"].generated == true
      assert by_path["main.go"].generated == false
    end

    test "init push_event includes lang and file_type for each file", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [
            %{"path" => "site.conf", "content" => "server {}", "lang" => "nginx"},
            %{"path" => "notes.txt", "content" => "# Notes", "file_type" => "markdown"},
            %{"path" => "main.go", "content" => "pkg main"}
          ],
          0,
          []
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      assert_push_event view, "init", %{files: files}

      by_path = Map.new(files, &{&1.path, &1})
      assert %{lang: "nginx", file_type: nil} = by_path["site.conf"]
      assert %{lang: nil, file_type: "markdown"} = by_path["notes.txt"]
      assert %{lang: nil, file_type: nil} = by_path["main.go"]
    end
  end

  describe "add_comment with file_path" do
    test "creates comment with file_path param", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "main.go", "content" => "pkg main"}],
          0,
          []
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Fix this",
        "file_path" => "main.go"
      })

      comments = Reviews.list_comments(review)
      assert length(comments) == 1
      assert hd(comments).file_path == "main.go"
    end
  end

  describe "add_comment" do
    test "creates a comment", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 2,
        "body" => "Great work!"
      })

      comments = Reviews.list_comments(review)
      assert length(comments) == 1
      assert hd(comments).body == "Great work!"
      assert hd(comments).start_line == 1
      assert hd(comments).end_line == 2
    end
  end

  describe "edit_comment" do
    test "updates own comment", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Original body"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("edit_comment", %{
        "id" => comment.id,
        "body" => "Updated body"
      })

      [updated] = Reviews.list_comments(review)
      assert updated.body == "Updated body"
    end

    test "cannot edit another user's comment", %{conn: conn, review: review} do
      other_identity = Ecto.UUID.generate()

      {:ok, _other_comment} =
        Reviews.create_comment(
          Scope.for_visitor(other_identity),
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Other's comment"}
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("edit_comment", %{
        "id" => comment.id,
        "body" => "Hacked body"
      })

      [unchanged] = Reviews.list_comments(review)
      assert unchanged.body == "Other's comment"
    end
  end

  describe "delete_comment" do
    test "removes own comment", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "To be deleted"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("delete_comment", %{"id" => comment.id})

      assert Reviews.list_comments(review) == []
    end

    test "cannot delete another user's comment", %{conn: conn, review: review} do
      other_identity = Ecto.UUID.generate()

      {:ok, _other_comment} =
        Reviews.create_comment(
          Scope.for_visitor(other_identity),
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Other's comment"}
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("delete_comment", %{"id" => comment.id})

      assert length(Reviews.list_comments(review)) == 1
    end
  end

  describe "set_display_name" do
    test "updates assign and reflects in new comments", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("set_display_name", %{"name" => "Alice"})

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Named comment"
      })

      [comment] = Reviews.list_comments(review)
      assert comment.author_display_name == "Alice"
    end

    test "does not broadcast to PubSub when display name is set", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("set_display_name", %{"name" => "Alice"})

      refute_receive {:comments_updated, _}, 100
      refute_receive {:display_name_changed, _}, 100
    end

    test "pushes display_name_updated to sender only", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("set_display_name", %{"name" => "Alice"})

      assert_push_event view, "display_name_updated", %{display_name: "Alice"}
    end

    test "ignores blank names", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("set_display_name", %{"name" => "Bob"})

      view
      |> element("#document-renderer")
      |> render_hook("set_display_name", %{"name" => "   "})

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Still Bob"
      })

      [comment] = Reviews.list_comments(review)
      assert comment.author_display_name == "Bob"
    end
  end

  describe "prompt mode" do
    test "renders split button with dropdown", %{conn: conn, review: review} do
      {:ok, _view, html} = live(conn, ~p"/r/#{review.token}")
      assert html =~ "Get prompt"
      assert html =~ "crit-split-btn"
      assert html =~ "Act on comments"
      assert html =~ "Full plan + comments"
    end

    test "defaults to local prompt mode", %{conn: conn, review: review} do
      {:ok, _view, html} = live(conn, ~p"/r/#{review.token}")
      assert html =~ "Act on comments"
      assert html =~ "crit fetch"
      assert html =~ "crit share"
    end

    test "switches to full_export mode", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      html =
        view
        |> element("#crit-prompt-panel")
        |> render()

      assert html =~ "crit fetch"

      render_click(view, "set_prompt_mode", %{"mode" => "full_export"})

      html =
        view
        |> element("#crit-prompt-panel")
        |> render()

      assert html =~ "/api/export/#{review.token}/review"
      assert html =~ "Full plan + comments"
    end

    test "switches back to local mode", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      render_click(view, "set_prompt_mode", %{"mode" => "full_export"})
      render_click(view, "set_prompt_mode", %{"mode" => "local"})

      html =
        view
        |> element("#crit-prompt-panel")
        |> render()

      assert html =~ "crit fetch"
      assert html =~ "Act on comments"
    end

    test "local prompt includes cli_args when present", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "plan.md", "content" => "# Test"}],
          1,
          [],
          [],
          cli_args: ["plan.md", "design.md"]
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      html =
        view
        |> element("#crit-prompt-panel")
        |> render()

      assert html =~ "crit plan.md design.md"
      assert html =~ "refresh the local review session"
    end

    test "local prompt omits refresh instruction when no cli_args", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      html =
        view
        |> element("#crit-prompt-panel")
        |> render()

      refute html =~ "refresh the local review session"
    end
  end

  describe "PubSub handle_info forwarding" do
    test "comments_full_sync pushes comments_full_sync event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      comments = Reviews.list_comments(review) |> Enum.map(&Reviews.serialize_comment/1)

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comments_full_sync, comments}
      )

      assert_push_event view, "comments_full_sync", %{comments: _comments}
    end

    test "comment_added pushes comment_added event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      payload = %{comment: %{id: Ecto.UUID.generate(), body: "test", author_identity: "someone"}}

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_added, payload}
      )

      assert_push_event view, "comment_added", %{comment: %{body: "test"}}
    end

    test "comment_updated pushes comment_updated event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      id = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_updated,
         %{id: id, body: "updated", updated_at: DateTime.to_iso8601(DateTime.utc_now())}}
      )

      assert_push_event view, "comment_updated", %{id: ^id, body: "updated"}
    end

    test "comment_deleted pushes comment_deleted event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      id = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_deleted, %{id: id}}
      )

      assert_push_event view, "comment_deleted", %{id: ^id}
    end

    test "comment_resolved pushes comment_resolved event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      id = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_resolved, %{id: id, resolved: true}}
      )

      assert_push_event view, "comment_resolved", %{id: ^id, resolved: true}
    end

    test "reply_added pushes reply_added event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      parent_id = Ecto.UUID.generate()

      payload = %{
        parent_id: parent_id,
        reply: %{id: Ecto.UUID.generate(), body: "reply", author_identity: "someone"}
      }

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:reply_added, payload}
      )

      assert_push_event view, "reply_added", %{parent_id: ^parent_id, reply: %{body: "reply"}}
    end

    test "reply_updated pushes reply_updated event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      id = Ecto.UUID.generate()
      parent_id = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:reply_updated, %{parent_id: parent_id, id: id, body: "edited reply"}}
      )

      assert_push_event view, "reply_updated", %{
        parent_id: ^parent_id,
        id: ^id,
        body: "edited reply"
      }
    end

    test "reply_deleted pushes reply_deleted event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      id = Ecto.UUID.generate()
      parent_id = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:reply_deleted, %{parent_id: parent_id, id: id}}
      )

      assert_push_event view, "reply_deleted", %{parent_id: ^parent_id, id: ^id}
    end

    test "display_name_changed pushes display_name_changed event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      identity = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:display_name_changed, %{identity: identity, name: "New Name"}}
      )

      assert_push_event view, "display_name_changed", %{identity: ^identity, name: "New Name"}
    end
  end

  describe "delta broadcasts from mutations" do
    test "add_comment pushes comment_added to sender", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 2,
        "body" => "Delta test"
      })

      assert_push_event view, "comment_added", %{comment: comment}
      assert comment.body == "Delta test"
      assert comment.start_line == 1
      assert comment.end_line == 2
      assert is_binary(comment.id)
      assert is_binary(comment.created_at)
      assert is_binary(comment.updated_at)
    end

    test "add_comment broadcasts comment_added to other viewers", %{conn: conn, review: review} do
      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Broadcast test"
      })

      assert_receive {:comment_added, %{comment: comment}}, 500
      assert comment.body == "Broadcast test"
    end

    test "add_comment payload matches serialize_comment/1 shape", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Shape test"
      })

      assert_push_event view, "comment_added", %{comment: comment}

      expected_keys =
        MapSet.new([
          :id,
          :start_line,
          :end_line,
          :body,
          :quote,
          :quote_offset,
          :scope,
          :author_identity,
          :author_display_name,
          :author_type,
          :user_id,
          :review_round,
          :file_path,
          :dom_anchor,
          :resolved,
          :resolved_round,
          :external_id,
          :anchor,
          :drifted,
          :created_at,
          :updated_at,
          :replies
        ])

      assert MapSet.new(Map.keys(comment)) == expected_keys
      assert comment.replies == []
    end

    test "edit_comment pushes comment_updated with id, body, updated_at", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Original"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("edit_comment", %{"id" => comment.id, "body" => "Edited"})

      assert_push_event view, "comment_updated", %{id: id, body: "Edited", updated_at: updated_at}
      assert id == comment.id
      assert is_binary(updated_at)
    end

    test "edit_comment broadcasts comment_updated to other viewers", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Original"
      })

      [comment] = Reviews.list_comments(review)

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("edit_comment", %{"id" => comment.id, "body" => "Edited"})

      assert_receive {:comment_updated, %{id: _, body: "Edited", updated_at: _}}, 500
    end

    test "delete_comment pushes comment_deleted with id", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "To delete"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("delete_comment", %{"id" => comment.id})

      assert_push_event view, "comment_deleted", %{id: id}
      assert id == comment.id
    end

    test "delete_comment broadcasts comment_deleted to other viewers", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "To delete"
      })

      [comment] = Reviews.list_comments(review)

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("delete_comment", %{"id" => comment.id})

      assert_receive {:comment_deleted, %{id: _}}, 500
    end

    test "resolve_comment pushes comment_resolved with id and resolved flag", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Resolve me"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("resolve_comment", %{"id" => comment.id, "resolved" => true})

      assert_push_event view, "comment_resolved", %{id: id, resolved: true}
      assert id == comment.id
    end

    test "resolve_comment broadcasts comment_resolved to other viewers", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Resolve me"
      })

      [comment] = Reviews.list_comments(review)

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("resolve_comment", %{"id" => comment.id, "resolved" => true})

      assert_receive {:comment_resolved, %{id: _, resolved: true}}, 500
    end

    test "add_reply pushes reply_added with parent_id and serialized reply", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Parent"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("add_reply", %{"comment_id" => comment.id, "body" => "My reply"})

      assert_push_event view, "reply_added", %{parent_id: parent_id, reply: reply}
      assert parent_id == comment.id
      assert reply.body == "My reply"
      assert is_binary(reply.id)
      assert is_binary(reply.created_at)
      assert Map.has_key?(reply, :author_identity)
      assert Map.has_key?(reply, :author_display_name)
    end

    test "add_reply broadcasts reply_added to other viewers", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Parent"
      })

      [comment] = Reviews.list_comments(review)

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_reply", %{"comment_id" => comment.id, "body" => "Broadcast reply"})

      assert_receive {:reply_added, %{parent_id: _, reply: %{body: "Broadcast reply"}}}, 500
    end

    test "edit_reply pushes reply_updated with parent_id, id, body", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Parent"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("add_reply", %{"comment_id" => comment.id, "body" => "Original reply"})

      [updated_comment] = Reviews.list_comments(review)
      [reply] = updated_comment.replies

      view
      |> element("#document-renderer")
      |> render_hook("edit_reply", %{"id" => reply.id, "body" => "Edited reply"})

      assert_push_event view, "reply_updated", %{
        parent_id: parent_id,
        id: reply_id,
        body: "Edited reply"
      }

      assert parent_id == comment.id
      assert reply_id == reply.id
    end

    test "add_reply works on review-scope comments (parity with line-anchored)", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "scope" => "review",
        "body" => "General feedback"
      })

      [comment] = Reviews.list_comments(review)
      assert comment.scope == "review"

      view
      |> element("#document-renderer")
      |> render_hook("add_reply", %{"comment_id" => comment.id, "body" => "reply on review"})

      assert_push_event view, "reply_added", %{parent_id: parent_id, reply: reply}
      assert parent_id == comment.id
      assert reply.body == "reply on review"

      [updated] = Reviews.list_comments(review)
      assert [%{body: "reply on review"}] = updated.replies
    end

    test "delete_reply pushes reply_deleted with parent_id and id", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Parent"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("add_reply", %{"comment_id" => comment.id, "body" => "To delete"})

      [updated_comment] = Reviews.list_comments(review)
      [reply] = updated_comment.replies

      view
      |> element("#document-renderer")
      |> render_hook("delete_reply", %{"id" => reply.id})

      assert_push_event view, "reply_deleted", %{parent_id: parent_id, id: reply_id}
      assert parent_id == comment.id
      assert reply_id == reply.id
    end

    test "unauthorized edit does not broadcast", %{conn: conn, review: review} do
      other_identity = Ecto.UUID.generate()

      {:ok, _other_comment} =
        Reviews.create_comment(
          Scope.for_visitor(other_identity),
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Other's comment"}
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      [comment] = Reviews.list_comments(review)

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("edit_comment", %{"id" => comment.id, "body" => "Hacked"})

      refute_receive {:comment_updated, _}, 100
    end

    test "unauthorized delete does not broadcast", %{conn: conn, review: review} do
      other_identity = Ecto.UUID.generate()

      {:ok, _other_comment} =
        Reviews.create_comment(
          Scope.for_visitor(other_identity),
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Other's comment"}
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      [comment] = Reviews.list_comments(review)

      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("delete_comment", %{"id" => comment.id})

      refute_receive {:comment_deleted, _}, 100
    end

    test "noop_refresh broadcasts comments_full_sync with all comments", %{
      conn: conn,
      review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Sync test"
      })

      # noop_refresh uses broadcast (not broadcast_from), so all subscribers get it
      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("noop_refresh", %{})

      assert_receive {:comments_full_sync, comments}, 500
      assert length(comments) == 1
      assert hd(comments).body == "Sync test"
    end
  end

  describe "add_comment with scope" do
    test "creates a file-scoped comment", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "main.go", "content" => "pkg main"}],
          0,
          []
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 0,
        "end_line" => 0,
        "body" => "File-level feedback",
        "file_path" => "main.go",
        "scope" => "file"
      })

      comments = Reviews.list_comments(review)
      assert length(comments) == 1
      assert hd(comments).scope == "file"
      assert hd(comments).file_path == "main.go"
    end

    test "creates a review-scoped comment", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "main.go", "content" => "pkg main"}],
          0,
          []
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 0,
        "end_line" => 0,
        "body" => "Overall review comment",
        "scope" => "review"
      })

      comments = Reviews.list_comments(review)
      assert length(comments) == 1
      assert hd(comments).scope == "review"
    end
  end

  describe "add_comment with quote" do
    test "creates a comment with a quoted snippet", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 2,
        "body" => "This snippet needs work",
        "quote" => "# Test Document\n\nLine 1"
      })

      comments = Reviews.list_comments(review)
      assert length(comments) == 1
      assert hd(comments).quote == "# Test Document\n\nLine 1"
    end

    test "quote is included in comment_added push event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Quoted comment",
        "quote" => "some code"
      })

      assert_push_event view, "comment_added", %{comment: comment}
      assert comment.quote == "some code"
    end
  end

  describe "toggle_round_diff" do
    test "enables round diff when previous round exists", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "main.go", "content" => "v1 content"}],
          0,
          []
        )

      # Create round 1 snapshot (the previous round)
      Reviews.create_round_snapshot(review.id, 1, "main.go", "v1 content")

      # Update review to round 2
      review
      |> Ecto.Changeset.change(review_round: 2)
      |> Crit.Repo.update!()

      # Create round 2 snapshot (the current round)
      Reviews.create_round_snapshot(review.id, 2, "main.go", "v2 content")

      review = Reviews.get_by_token(review.token)
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      render_click(view, "toggle_round_diff")

      assert_push_event view, "round_diff_updated", %{enabled: true, snapshots: snapshots}
      assert snapshots["main.go"] == "v1 content"
    end

    test "disables round diff on second toggle", %{conn: conn} do
      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "main.go", "content" => "v1 content"}],
          0,
          []
        )

      Reviews.create_round_snapshot(review.id, 1, "main.go", "v1 content")

      review
      |> Ecto.Changeset.change(review_round: 2)
      |> Crit.Repo.update!()

      Reviews.create_round_snapshot(review.id, 2, "main.go", "v2 content")

      review = Reviews.get_by_token(review.token)
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      # Enable then disable
      render_click(view, "toggle_round_diff")
      render_click(view, "toggle_round_diff")

      assert_push_event view, "round_diff_updated", %{enabled: false, snapshots: %{}}
    end
  end

  describe "set_diff_mode" do
    test "switches to unified mode and pushes event", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      render_click(view, "set_diff_mode", %{"mode" => "unified"})

      assert_push_event view, "diff_mode_updated", %{mode: "unified"}
    end

    test "switches back to split mode", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      render_click(view, "set_diff_mode", %{"mode" => "unified"})
      render_click(view, "set_diff_mode", %{"mode" => "split"})

      assert_push_event view, "diff_mode_updated", %{mode: "split"}
    end
  end

  describe "authenticated user mount" do
    test "uses current_user identity and name", %{conn: conn, review: review} do
      {:ok, user} =
        Crit.Accounts.find_or_create_from_oauth("github", %{
          "sub" => "review_uid_#{System.unique_integer()}",
          "email" => "reviewer@example.com",
          "name" => "Reviewer"
        })

      conn = init_test_session(conn, %{user_id: user.id})
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      # Add a comment — it should use the user's name
      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "Auth comment"
      })

      [comment] = Reviews.list_comments(review)
      assert comment.author_display_name == "Reviewer"
      # Authenticated comments now flow through user_id (verified FK).
      # author_identity (the session-owner token) is NULL for them.
      assert comment.user_id == user.id
      assert comment.author_identity == nil
    end
  end

  describe "reply permissions" do
    test "cannot edit another user's reply", %{conn: conn, review: review} do
      other_identity = Ecto.UUID.generate()
      other_scope = Scope.for_visitor(other_identity)

      {:ok, parent} =
        Reviews.create_comment(
          other_scope,
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Parent comment"}
        )

      {:ok, reply} =
        Reviews.create_reply(
          other_scope,
          parent.id,
          %{"body" => "Other's reply"},
          review.id
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("edit_reply", %{"id" => reply.id, "body" => "Hacked reply"})

      [updated_parent] = Reviews.list_comments(review)
      [unchanged_reply] = updated_parent.replies
      assert unchanged_reply.body == "Other's reply"
    end

    test "cannot delete another user's reply", %{conn: conn, review: review} do
      other_identity = Ecto.UUID.generate()
      other_scope = Scope.for_visitor(other_identity)

      {:ok, parent} =
        Reviews.create_comment(
          other_scope,
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Parent comment"}
        )

      {:ok, _reply} =
        Reviews.create_reply(
          other_scope,
          parent.id,
          %{"body" => "Other's reply"},
          review.id
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      [parent] = Reviews.list_comments(review)
      [reply] = parent.replies

      view
      |> element("#document-renderer")
      |> render_hook("delete_reply", %{"id" => reply.id})

      [updated_parent] = Reviews.list_comments(review)
      assert length(updated_parent.replies) == 1
    end
  end

  describe "resolve_comment permissions" do
    test "can unresolve a previously resolved comment", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      view
      |> element("#document-renderer")
      |> render_hook("add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "To resolve"
      })

      [comment] = Reviews.list_comments(review)

      view
      |> element("#document-renderer")
      |> render_hook("resolve_comment", %{"id" => comment.id, "resolved" => true})

      view
      |> element("#document-renderer")
      |> render_hook("resolve_comment", %{"id" => comment.id, "resolved" => false})

      assert_push_event view, "comment_resolved", %{id: _, resolved: false}

      [updated] = Reviews.list_comments(review)
      assert updated.resolved == false
    end

    test "reports authorization and missing-comment failures", %{conn: conn, review: review} do
      other_scope = Scope.for_visitor(Ecto.UUID.generate())

      {:ok, comment} =
        Reviews.create_comment(
          other_scope,
          review,
          %{"start_line" => 1, "end_line" => 1, "body" => "Other's comment"}
        )

      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      renderer = element(view, "#document-renderer")

      render_hook(renderer, "resolve_comment", %{"id" => comment.id, "resolved" => true})
      assert render(view) =~ "Only the comment author or review owner can resolve this."

      render_hook(renderer, "resolve_comment", %{
        "id" => Ecto.UUID.generate(),
        "resolved" => true
      })

      assert render(view) =~ "Failed to update comment."
    end
  end

  describe "mutation failure replies" do
    test "reports missing comment failures", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      renderer = element(view, "#document-renderer")
      missing_id = Ecto.UUID.generate()

      render_hook(renderer, "edit_comment", %{"id" => missing_id, "body" => "Updated"})
      assert render(view) =~ "Failed to update comment."

      render_hook(renderer, "delete_comment", %{"id" => missing_id})
      assert render(view) =~ "Failed to delete comment."
    end

    test "reports missing reply failures", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      renderer = element(view, "#document-renderer")
      missing_id = Ecto.UUID.generate()

      render_hook(renderer, "edit_reply", %{"id" => missing_id, "body" => "Updated"})
      assert render(view) =~ "Failed to update reply."

      render_hook(renderer, "delete_reply", %{"id" => missing_id})
      assert render(view) =~ "Failed to delete reply."
    end
  end

  describe "demo mode filtering in handle_info" do
    setup %{conn: conn} do
      Application.put_env(:crit, :demo_review_token, "demo-token-123")

      {:ok, review} =
        Reviews.create_review(
          anon_scope(),
          [%{"path" => "demo.md", "content" => "# Demo"}],
          0,
          []
        )

      # Override the review token to match the demo config
      review
      |> Ecto.Changeset.change(token: "demo-token-123")
      |> Crit.Repo.update!()

      review = Reviews.get_by_token("demo-token-123")

      on_exit(fn -> Application.delete_env(:crit, :demo_review_token) end)

      %{conn: conn, demo_review: review}
    end

    test "drops comment_added from foreign identity in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      foreign_identity = Ecto.UUID.generate()

      payload = %{
        comment: %{
          id: Ecto.UUID.generate(),
          body: "foreign",
          author_identity: foreign_identity
        }
      }

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_added, payload}
      )

      refute_push_event view, "comment_added", %{}
    end

    test "passes comment_added for imported identity in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      payload = %{
        comment: %{
          id: Ecto.UUID.generate(),
          body: "imported comment",
          author_identity: "imported"
        }
      }

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_added, payload}
      )

      assert_push_event view, "comment_added", %{comment: %{author_identity: "imported"}}
    end

    test "passes comment_updated even without author_identity in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comment_updated,
         %{
           id: Ecto.UUID.generate(),
           body: "updated body",
           updated_at: DateTime.to_iso8601(DateTime.utc_now())
         }}
      )

      assert_push_event view, "comment_updated", %{body: "updated body"}
    end

    test "drops reply_added from foreign identity in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      foreign_identity = Ecto.UUID.generate()

      payload = %{
        parent_id: Ecto.UUID.generate(),
        reply: %{
          id: Ecto.UUID.generate(),
          body: "foreign reply",
          author_identity: foreign_identity
        }
      }

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:reply_added, payload}
      )

      refute_push_event view, "reply_added", %{}
    end

    test "passes reply_added for own identity in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      # Get the identity assigned during mount
      own_identity = :sys.get_state(view.pid).socket.assigns.current_scope.identity

      payload = %{
        parent_id: Ecto.UUID.generate(),
        reply: %{
          id: Ecto.UUID.generate(),
          body: "own reply",
          author_identity: own_identity
        }
      }

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:reply_added, payload}
      )

      assert_push_event view, "reply_added", %{reply: %{body: "own reply"}}
    end

    test "filters comments_full_sync to only own and imported in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      own_identity = :sys.get_state(view.pid).socket.assigns.current_scope.identity
      foreign_identity = Ecto.UUID.generate()

      comments = [
        %{
          id: Ecto.UUID.generate(),
          body: "imported comment",
          author_identity: "imported",
          replies: []
        },
        %{
          id: Ecto.UUID.generate(),
          body: "own comment",
          author_identity: own_identity,
          replies: []
        },
        %{
          id: Ecto.UUID.generate(),
          body: "foreign comment",
          author_identity: foreign_identity,
          replies: []
        }
      ]

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comments_full_sync, comments}
      )

      assert_push_event view, "comments_full_sync", %{comments: filtered}
      assert length(filtered) == 2
      bodies = Enum.map(filtered, & &1.body)
      assert "imported comment" in bodies
      assert "own comment" in bodies
      refute "foreign comment" in bodies
    end

    test "filters replies inside comments_full_sync in demo mode", %{
      conn: conn,
      demo_review: review
    } do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      own_identity = :sys.get_state(view.pid).socket.assigns.current_scope.identity

      comments = [
        %{
          id: Ecto.UUID.generate(),
          body: "parent",
          author_identity: "imported",
          replies: [
            %{
              id: Ecto.UUID.generate(),
              body: "own reply",
              author_identity: own_identity
            },
            %{
              id: Ecto.UUID.generate(),
              body: "foreign reply",
              author_identity: Ecto.UUID.generate()
            }
          ]
        }
      ]

      Phoenix.PubSub.broadcast(
        Crit.PubSub,
        "review:#{review.token}",
        {:comments_full_sync, comments}
      )

      assert_push_event view, "comments_full_sync", %{comments: filtered}
      assert length(filtered) == 1
      [parent] = filtered
      assert length(parent.replies) == 1
      assert hd(parent.replies).body == "own reply"
    end
  end

  describe "new round shared while the page is open" do
    defp reshare(review, content) do
      {:ok, :updated, updated} =
        Reviews.upsert_review(anon_scope(), review.token, review.delete_token, %{
          "files" => [%{"path" => "test.md", "content" => content}]
        })

      updated
    end

    test "init sends the round the page rendered", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      round = review.review_round
      assert_push_event view, "init", %{review_round: ^round}
    end

    test "the page shows a reload notice", %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      refute has_element?(view, "#crit-new-round-banner")

      reshare(review, "# Changed\n\nNew text")

      assert render(view) =~ "newer version"
      assert has_element?(view, "#crit-new-round-banner a", "Reload")
    end

    test "a line comment on the old round is rejected and not saved",
         %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      old_round = review.review_round
      reshare(review, "# Changed\n\nNew text")

      reply =
        view
        |> element("#document-renderer")
        |> render_hook("add_comment", %{
          "start_line" => 1,
          "end_line" => 1,
          "body" => "on old lines",
          "review_round" => old_round
        })

      assert reply =~ "newer version"
      assert Reviews.list_comments(review) == []
    end

    test "the reply names the stale round so the hook keeps the draft",
         %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
      old_round = review.review_round
      reshare(review, "# Changed\n\nNew text")

      render_hook(view, "add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "on old lines",
        "review_round" => old_round
      })

      assert_reply view, %{ok: false, code: "stale_round", error: error}
      assert error =~ "This file changed after you selected these lines."
    end

    test "a broadcast for a round the page already has shows no notice",
         %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      for round <- [review.review_round, review.review_round - 1] do
        send(view.pid, {:round_changed, review.id, round})
      end

      send(view.pid, {:round_changed, Ecto.UUID.generate(), review.review_round + 5})

      refute has_element?(view, "#crit-new-round-banner")
    end

    test "a stale_round rejection shows the notice even without a broadcast",
         %{conn: conn, review: review} do
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      # Move the round on in the DB only, so no broadcast reaches the page.
      review
      |> Ecto.Changeset.change(review_round: review.review_round + 1)
      |> Crit.Repo.update!()

      render_hook(view, "add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "on old lines",
        "review_round" => review.review_round
      })

      assert_reply view, %{ok: false, code: "stale_round"}
      assert has_element?(view, "#crit-new-round-banner")
      assert Reviews.list_comments(review) == []
    end

    test "a line comment on the current round saves with that round",
         %{conn: conn, review: review} do
      updated = reshare(review, "# Changed\n\nNew text")
      {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")

      render_hook(view, "add_comment", %{
        "start_line" => 1,
        "end_line" => 1,
        "body" => "current",
        "review_round" => updated.review_round
      })

      assert_reply view, %{ok: true}
      assert [comment] = Reviews.list_comments(review)
      assert comment.review_round == updated.review_round
    end
  end
end
