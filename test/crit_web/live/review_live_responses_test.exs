defmodule CritWeb.ReviewLiveResponsesTest do
  @moduledoc """
  Draft comments and responses on the review page: drafts stay with their
  author (page, PubSub), submit publishes them to everyone, "Add single
  comment", the response history, and the Finish review control.
  """
  # Sets :selfhosted, which other modules read: run alone.
  use CritWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Crit.AccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.Reviews

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    previous = Application.fetch_env(:crit, :selfhosted)
    Application.put_env(:crit, :selfhosted, false)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:crit, :selfhosted, value)
        :error -> Application.delete_env(:crit, :selfhosted)
      end
    end)

    owner = oauth_user_fixture(%{name: "Owner"})
    ana = oauth_user_fixture(%{name: "Ana"})
    ben = oauth_user_fixture(%{name: "Ben"})
    {:ok, review} = Reviews.create_review(Scope.for_user(owner), @files, 0, [], [], [])

    %{owner: owner, ana: ana, ben: ben, review: review}
  end

  defp open(conn, user, review) do
    conn = if user, do: log_in_user(conn, user), else: conn
    {:ok, view, _html} = live(conn, ~p"/r/#{review.token}")
    view
  end

  defp add_comment(view, body, mode) do
    params = %{"start_line" => 3, "end_line" => 3, "body" => body, "file_path" => "plan.md"}
    params = if mode, do: Map.put(params, "mode", mode), else: params
    view |> element("#document-renderer") |> render_hook("add_comment", params)
  end

  # What the Finish review hook sends (main half or dialog).
  defp submit(view, state, body) do
    view
    |> element("#responseControl")
    |> render_hook("submit_response", %{"state" => state, "body" => body})
  end

  test "a draft reaches only its author's page, then everyone on submit", ctx do
    ana_view = open(build_conn(), ctx.ana, ctx.review)
    ben_view = open(build_conn(), ctx.ben, ctx.review)
    Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{ctx.review.token}")

    add_comment(ana_view, "ana's draft", "pending")

    assert_push_event ana_view, "comment_added", %{comment: %{body: "ana's draft", pending: true}}
    refute_receive {:comment_added, _}, 100
    assert has_element?(ana_view, "#responsePendingCount", "1")

    # A page opened now doesn't get the draft either.
    late_view = open(build_conn(), ctx.ben, ctx.review)
    assert_push_event late_view, "init", %{comments: []}

    submit(ana_view, "approved", "ship it")

    assert_receive {:response_submitted, %{response: %{state: "approved"}, comments: [comment]}}
    assert comment.body == "ana's draft"
    refute comment.pending

    for view <- [ana_view, ben_view] do
      assert_push_event view, "response_submitted", %{
        response: %{state: "approved", body: "ship it", author: "Ana"},
        comments: [%{body: "ana's draft", pending: false}]
      }
    end

    refute has_element?(ana_view, "#responsePendingCount:not([hidden])")
  end

  test "editing, resolving and deleting a draft isn't broadcast", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)
    add_comment(view, "draft", "pending")
    assert_push_event view, "comment_added", %{comment: %{id: id}}
    Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{ctx.review.token}")

    view
    |> element("#document-renderer")
    |> render_hook("edit_comment", %{"id" => id, "body" => "edited secret"})

    view
    |> element("#document-renderer")
    |> render_hook("resolve_comment", %{"id" => id, "resolved" => true})

    view
    |> element("#document-renderer")
    |> render_hook("add_reply", %{"comment_id" => id, "body" => "note"})

    view |> element("#document-renderer") |> render_hook("delete_comment", %{"id" => id})

    refute_receive {:comment_updated, _}, 100
    refute_receive {:comment_resolved, _}, 10
    refute_receive {:reply_added, _}, 10
    refute_receive {:comment_deleted, _}, 10
  end

  test "editing and deleting a reply under a draft reaches only the author's page", ctx do
    ana_view = open(build_conn(), ctx.ana, ctx.review)
    ben_view = open(build_conn(), ctx.ben, ctx.review)
    add_comment(ana_view, "draft", "pending")
    assert_push_event ana_view, "comment_added", %{comment: %{id: parent_id}}

    ana_view
    |> element("#document-renderer")
    |> render_hook("add_reply", %{"comment_id" => parent_id, "body" => "note"})

    assert_push_event ana_view, "reply_added", %{reply: %{id: reply_id}}
    Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{ctx.review.token}")

    ana_view
    |> element("#document-renderer")
    |> render_hook("edit_reply", %{"id" => reply_id, "body" => "edited secret"})

    assert_push_event ana_view, "reply_updated", %{id: ^reply_id, body: "edited secret"}

    ana_view |> element("#document-renderer") |> render_hook("delete_reply", %{"id" => reply_id})
    assert_push_event ana_view, "reply_deleted", %{id: ^reply_id}

    refute_receive {:reply_updated, _}, 100
    refute_receive {:reply_deleted, _}, 10
    refute_push_event ben_view, "reply_updated", %{}
    refute_push_event ben_view, "reply_deleted", %{}
    refute render(ben_view) =~ "edited secret"
  end

  test "editing and deleting a reply under a published comment is still broadcast", ctx do
    ana_view = open(build_conn(), ctx.ana, ctx.review)
    ben_view = open(build_conn(), ctx.ben, ctx.review)
    add_comment(ana_view, "public", nil)
    assert_push_event ana_view, "comment_added", %{comment: %{id: parent_id, pending: false}}

    ana_view
    |> element("#document-renderer")
    |> render_hook("add_reply", %{"comment_id" => parent_id, "body" => "note"})

    assert_push_event ana_view, "reply_added", %{reply: %{id: reply_id}}

    ana_view
    |> element("#document-renderer")
    |> render_hook("edit_reply", %{"id" => reply_id, "body" => "edited"})

    assert_push_event ben_view, "reply_updated", %{id: ^reply_id, body: "edited"}

    ana_view |> element("#document-renderer") |> render_hook("delete_reply", %{"id" => reply_id})
    assert_push_event ben_view, "reply_deleted", %{id: ^reply_id}
  end

  test "noop_refresh never sends one reader's drafts to another", ctx do
    ana_view = open(build_conn(), ctx.ana, ctx.review)
    ben_view = open(build_conn(), ctx.ben, ctx.review)
    add_comment(ana_view, "ana's draft", "pending")

    ben_view |> element("#document-renderer") |> render_hook("noop_refresh", %{})

    assert_push_event ben_view, "comments_full_sync", %{comments: []}
    assert_push_event ana_view, "comments_full_sync", %{comments: [%{body: "ana's draft"}]}
  end

  test "Add single comment posts at once as a commented response", ctx do
    ana_view = open(build_conn(), ctx.ana, ctx.review)
    ben_view = open(build_conn(), ctx.ben, ctx.review)

    add_comment(ana_view, "one-off", "single")

    for view <- [ana_view, ben_view] do
      assert_push_event view, "response_submitted", %{
        response: %{state: "commented", comment_ids: [comment_id]},
        comments: [%{id: comment_id, body: "one-off", pending: false}]
      }
    end

    assert [%{state: :commented}] = Reviews.list_responses(ctx.review)
  end

  test "the response history comes with the page, each state included", ctx do
    for state <- ~w(commented approved changes_requested) do
      {:ok, _} =
        Reviews.submit_response(Scope.for_user(ctx.ana), ctx.review, %{
          "state" => state,
          "body" => "Summary"
        })
    end

    view = open(build_conn(), ctx.ben, ctx.review)

    assert_push_event view, "init", %{responses: responses, can_respond: true}

    assert Enum.map(responses, &{&1.state, &1.author, &1.review_round}) == [
             {"commented", "Ana", 0},
             {"approved", "Ana", 0},
             {"changes_requested", "Ana", 0}
           ]
  end

  test "a reviewer gets all three verdicts, Approve by default with nothing pending", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)

    for state <- ~w(approved changes_requested commented) do
      assert has_element?(
               view,
               ~s|#responseForm input[name="state"][value="#{state}"]:not([disabled])|
             )
    end

    assert has_element?(view, ~s(#responseForm input[value="approved"][checked]))
    assert has_element?(view, ~s(#finishBtn[title="Finish as Approve"]), "Finish review")
    assert has_element?(view, "#responsePendingCount[hidden]")
    refute has_element?(view, "#finishBtn .crit-sr-only")
    refute has_element?(view, ".crit-response-creator-note")
    assert has_element?(view, ~s(#responseToggle[aria-label="Choose a verdict"]))
  end

  test "with a draft the default is Comment and the count shows", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)
    add_comment(view, "draft", "pending")

    assert has_element?(view, ~s(#finishBtn[title="Finish as Comment"]))
    assert has_element?(view, "#responsePendingCount:not([hidden])", "1")
    assert has_element?(view, "#finishBtn .crit-sr-only", ", 1 pending comment")
  end

  test "finishing answers the hook and says what was sent", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)

    submit(view, "approved", "")
    assert_reply view, %{ok: true, message: "Review finished: Approve."}
    assert [%{state: :approved, body: nil}] = Reviews.list_responses(ctx.review)
  end

  test "Comment with nothing to send is refused", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)

    submit(view, "commented", "   ")
    assert_reply view, %{ok: false, code: "nothing_to_send"}

    submit(view, "changes_requested", "")
    assert_reply view, %{ok: false, code: "nothing_to_send"}
    assert Reviews.list_responses(ctx.review) == []
  end

  test "a draft written in another tab can be sent from this one", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)

    # This page counted 0 drafts when it opened.
    {:ok, _} =
      Reviews.create_comment(
        Scope.for_user(ctx.ana),
        ctx.review,
        %{"start_line" => 3, "end_line" => 3, "body" => "from tab 2", "scope" => "line"},
        file_path: "plan.md",
        pending: true
      )

    submit(view, "commented", "")
    assert_reply view, %{ok: true}
    assert [%{state: :commented}] = Reviews.list_responses(ctx.review)
  end

  test "a failed submit answers with the error for the dialog", ctx do
    ctx.review |> Ecto.Changeset.change(comment_policy: :disallowed) |> Crit.Repo.update!()

    {:ok, _} =
      Reviews.create_comment(
        Scope.for_user(ctx.ana),
        %{ctx.review | comment_policy: :logged_in_only},
        %{"start_line" => 3, "end_line" => 3, "body" => "old draft", "scope" => "line"},
        file_path: "plan.md",
        pending: true
      )

    view = open(build_conn(), ctx.ana, ctx.review)
    submit(view, "commented", "")
    assert_reply view, %{ok: false, error: "Comments are turned off" <> _}
  end

  test "responses are rate limited per reader and review", ctx do
    view = open(build_conn(), ctx.ana, ctx.review)

    for _ <- 1..10 do
      submit(view, "approved", "")
      assert_reply view, %{ok: true}
    end

    submit(view, "approved", "")
    assert_reply view, %{ok: false, error: "Too many responses" <> _}

    add_comment(view, "one more", "single")
    assert_reply view, %{ok: false, error: "Too many responses" <> _}

    # Drafts don't send anything, so they aren't limited.
    add_comment(view, "a draft", "pending")
    assert_reply view, %{ok: true}

    # Another reader has their own budget.
    ben_view = open(build_conn(), ctx.ben, ctx.review)
    submit(ben_view, "approved", "")
    assert_reply ben_view, %{ok: true}
  end

  test "deleting someone else's draft is refused and keeps the counts", ctx do
    {:ok, ana_draft} =
      Reviews.create_comment(
        Scope.for_user(ctx.ana),
        ctx.review,
        %{"start_line" => 3, "end_line" => 3, "body" => "private", "scope" => "line"},
        file_path: "plan.md",
        pending: true
      )

    ben_view = open(build_conn(), ctx.ben, ctx.review)
    add_comment(ben_view, "ben's draft", "pending")
    assert has_element?(ben_view, "#responsePendingCount", "1")

    ben_view
    |> element("#document-renderer")
    |> render_hook("delete_comment", %{"id" => ana_draft.id})

    assert_reply ben_view, %{ok: false}
    assert has_element?(ben_view, "#responsePendingCount", "1")
    assert Crit.Repo.get(Crit.Comment, ana_draft.id)
  end

  test "the review's creator can only comment", ctx do
    view = open(build_conn(), ctx.owner, ctx.review)

    assert has_element?(view, ~s|#responseForm input[value="commented"][checked]:not([disabled])|)
    assert has_element?(view, ~s(#responseForm input[value="approved"][disabled]))
    assert has_element?(view, ~s(#responseForm input[value="changes_requested"][disabled]))
    assert has_element?(view, ~s(#finishBtn[title="Finish as Comment"]))

    assert has_element?(
             view,
             ~s(fieldset[aria-describedby="responseCreator"] #responseCreator),
             "You created this review, so you can only comment."
           )

    submit(view, "approved", "lgtm")
    assert_reply view, %{ok: false}
    assert Reviews.list_responses(ctx.review) == []

    submit(view, "commented", "addressed")
    assert [%{state: :commented}] = Reviews.list_responses(ctx.review)
  end

  test "anonymous readers get no response control and can't write drafts", ctx do
    view = open(build_conn(), nil, ctx.review)
    assert_push_event view, "init", %{can_respond: false}
    refute has_element?(view, "#responseControl")

    assert render_hook(view |> element("#document-renderer"), "add_comment", %{
             "start_line" => 3,
             "end_line" => 3,
             "body" => "x",
             "mode" => "pending"
           })

    assert Reviews.list_comments(ctx.review, %Scope{}) == []
    assert Reviews.list_responses(ctx.review) == []
  end
end
