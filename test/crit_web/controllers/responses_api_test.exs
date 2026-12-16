defmodule CritWeb.ResponsesApiTest do
  @moduledoc """
  The responses API (`/api/reviews/:token/responses`, `/status`), the
  `responses` key on share payloads, and drafts staying out of every API
  read path (comments, exports).
  """
  use CritWeb.ConnCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts
  alias Crit.Accounts.Scope
  alias Crit.Reviews

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2"}]

  setup do
    owner = oauth_user_fixture(%{name: "Owner"})
    reviewer = oauth_user_fixture(%{name: "Ana"})
    {:ok, review} = Reviews.create_review(Scope.for_user(owner), @files, 0, [], [], [])

    %{owner: owner, reviewer: reviewer, review: review}
  end

  # A fresh IP per request: the per-IP limits are on in tests and 127.0.0.1
  # is shared by the whole suite.
  defp anon_conn do
    %{build_conn() | remote_ip: {10, :rand.uniform(250), :rand.uniform(250), :rand.uniform(250)}}
  end

  defp bearer(token), do: anon_conn() |> put_req_header("authorization", "Bearer " <> token)

  defp user_conn(user) do
    {:ok, {token, _}} = Accounts.create_token(user, "cli")
    bearer(token)
  end

  defp draft(user, review, body) do
    {:ok, comment} =
      Reviews.create_comment(
        Scope.for_user(user),
        review,
        %{"body" => body, "scope" => "review"},
        pending: true
      )

    comment
  end

  defp published(review, body) do
    {:ok, comment} =
      Reviews.create_comment(Scope.for_visitor("anon", "Anon"), review, %{
        "body" => body,
        "scope" => "review"
      })

    comment
  end

  describe "drafts on API read paths" do
    test "GET /comments hides other people's drafts and stays a bare array", ctx do
      draft(ctx.reviewer, ctx.review, "ana's draft")
      published(ctx.review, "published")

      for conn <- [anon_conn(), user_conn(ctx.owner)] do
        body = conn |> get(~p"/api/reviews/#{ctx.review.token}/comments") |> json_response(200)
        assert is_list(body)
        assert Enum.map(body, & &1["body"]) == ["published"]
        assert hd(body)["pending"] == false
      end

      # Without include_drafts, the author gets published comments only:
      # released CLIs would re-share a draft as a published comment.
      plain =
        ctx.reviewer
        |> user_conn()
        |> get(~p"/api/reviews/#{ctx.review.token}/comments")
        |> json_response(200)

      assert Enum.map(plain, & &1["body"]) == ["published"]

      own =
        ctx.reviewer
        |> user_conn()
        |> get(~p"/api/reviews/#{ctx.review.token}/comments?include_drafts=1")
        |> json_response(200)

      assert own |> Enum.map(&{&1["body"], &1["pending"]}) |> Enum.sort() ==
               [{"ana's draft", true}, {"published", false}]

      # Nobody else gets someone's drafts, include_drafts or not.
      other =
        ctx.owner
        |> user_conn()
        |> get(~p"/api/reviews/#{ctx.review.token}/comments?include_drafts=1")
        |> json_response(200)

      assert Enum.map(other, & &1["body"]) == ["published"]
    end

    test "exports leave drafts out", ctx do
      line = %{"start_line" => 3, "end_line" => 3, "scope" => "line"}

      {:ok, _} =
        Reviews.create_comment(
          Scope.for_user(ctx.reviewer),
          ctx.review,
          Map.put(line, "body", "secret draft"),
          file_path: "plan.md",
          pending: true
        )

      {:ok, _} =
        Reviews.create_comment(
          Scope.for_visitor("anon", "Anon"),
          ctx.review,
          Map.put(line, "body", "visible note"),
          file_path: "plan.md"
        )

      md = anon_conn() |> get(~p"/api/export/#{ctx.review.token}/review") |> response(200)
      assert md =~ "visible note"
      refute md =~ "secret draft"

      json =
        ctx.owner
        |> user_conn()
        |> get(~p"/api/export/#{ctx.review.token}/comments")
        |> response(200)

      assert json =~ "visible note"
      refute json =~ "secret draft"
    end

    test "drafts appear in GET /comments once the response is submitted", ctx do
      draft(ctx.reviewer, ctx.review, "draft")

      assert [] ==
               anon_conn()
               |> get(~p"/api/reviews/#{ctx.review.token}/comments")
               |> json_response(200)

      ctx.reviewer
      |> user_conn()
      |> post(~p"/api/reviews/#{ctx.review.token}/responses", %{state: "commented"})
      |> json_response(201)

      assert [%{"body" => "draft", "pending" => false, "response_id" => rid}] =
               anon_conn()
               |> get(~p"/api/reviews/#{ctx.review.token}/comments")
               |> json_response(200)

      assert is_binary(rid)
    end
  end

  describe "POST /api/reviews/:token/responses" do
    test "a signed-in reviewer submits a response", ctx do
      d = draft(ctx.reviewer, ctx.review, "fix this")

      body =
        ctx.reviewer
        |> user_conn()
        |> post(~p"/api/reviews/#{ctx.review.token}/responses", %{
          state: "changes_requested",
          body: "two things"
        })
        |> json_response(201)

      assert %{
               "id" => _,
               "review_round" => 0,
               "state" => "changes_requested",
               "body" => "two things",
               "author" => "Ana",
               "author_type" => "user",
               "origin" => "web",
               "external_id" => nil,
               "submitted_at" => _,
               "comment_ids" => [comment_id],
               "comment_external_ids" => []
             } = body

      assert body["user_id"] == ctx.reviewer.id
      assert comment_id == d.id
    end

    test "anonymous callers get a 401", ctx do
      conn =
        post(anon_conn(), ~p"/api/reviews/#{ctx.review.token}/responses", %{state: "approved"})

      assert json_response(conn, 401)["error"] =~ "Sign in"
    end

    test "the review's creator can only send commented", ctx do
      conn = user_conn(ctx.owner)

      assert conn
             |> post(~p"/api/reviews/#{ctx.review.token}/responses", %{state: "approved"})
             |> json_response(403)

      assert user_conn(ctx.owner)
             |> post(~p"/api/reviews/#{ctx.review.token}/responses", %{
               state: "commented",
               body: "Summary"
             })
             |> json_response(201)
    end

    test "an unknown state is a 422", ctx do
      assert ctx.reviewer
             |> user_conn()
             |> post(~p"/api/reviews/#{ctx.review.token}/responses", %{state: "lgtm"})
             |> json_response(422)
    end

    test "commented with no body and no drafts is a 422 nothing_to_send", ctx do
      conn =
        ctx.reviewer
        |> user_conn()
        |> post(~p"/api/reviews/#{ctx.review.token}/responses", %{state: "commented", body: " "})

      assert %{"error" => "nothing_to_send"} = json_response(conn, 422)
      assert Reviews.list_responses(ctx.review) == []
    end

    test "a service account can send commented on its own review, with comments:write", ctx do
      org = organization_fixture(ctx.owner)
      sa = service_account_fixture(org, %{"name" => "fixer"})
      {:ok, own} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [], [])
      {token, _} = service_account_token_fixture(sa)

      body =
        token
        |> bearer()
        |> post(~p"/api/reviews/#{own.token}/responses", %{
          state: "commented",
          body: "addressed X"
        })
        |> json_response(201)

      assert body["author"] == "fixer[bot]"
      assert body["author_type"] == "service_account"

      assert token
             |> bearer()
             |> post(~p"/api/reviews/#{own.token}/responses", %{state: "approved"})
             |> json_response(403)

      {read_only, _} = service_account_token_fixture(sa, %{scopes: ["comments:read"]})

      assert read_only
             |> bearer()
             |> post(~p"/api/reviews/#{own.token}/responses", %{state: "commented"})
             |> json_response(403)
    end

    test "a non-member gets a 404 on an org review", ctx do
      org = organization_fixture(ctx.owner)

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      assert ctx.reviewer
             |> user_conn()
             |> post(~p"/api/reviews/#{review.token}/responses", %{state: "approved"})
             |> json_response(404)
    end
  end

  describe "GET /api/reviews/:token/responses" do
    test "lists every response oldest first, comments by id and external_id", ctx do
      {:ok, _} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{
          "state" => "commented",
          "body" => "Summary"
        })

      {:ok, _} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{"state" => "approved"})

      body =
        anon_conn() |> get(~p"/api/reviews/#{ctx.review.token}/responses") |> json_response(200)

      assert Enum.map(body, & &1["state"]) == ["commented", "approved"]

      assert Enum.all?(
               body,
               &(Map.has_key?(&1, "comment_ids") and Map.has_key?(&1, "comment_external_ids"))
             )
    end

    test "a re-share after crit fetch keeps the response's comment_ids", ctx do
      comment = draft(ctx.reviewer, ctx.review, "needs a test")

      {:ok, _} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{
          "state" => "changes_requested",
          "body" => "Summary"
        })

      list = fn ->
        anon_conn() |> get(~p"/api/reviews/#{ctx.review.token}/responses") |> json_response(200)
      end

      assert [%{"comment_ids" => [id]}] = list.()
      assert id == comment.id

      # The sharer's CLI sends the fetched comment back with its crit-web id.
      assert ctx.owner
             |> user_conn()
             |> put_req_header("content-type", "application/json")
             |> put(~p"/api/reviews/#{ctx.review.token}", %{
               delete_token: ctx.review.delete_token,
               files: @files,
               comments: [
                 %{
                   external_id: "web-1",
                   web_id: comment.id,
                   user_id: ctx.reviewer.id,
                   scope: "review",
                   body: "needs a test",
                   resolved: true
                 }
               ]
             })
             |> json_response(200)

      assert [%{"comment_ids" => [^id]}] = list.()

      [kept] = Reviews.list_comments(ctx.review)
      assert kept.id == comment.id
      assert kept.user_id == ctx.reviewer.id
      assert kept.resolved
      refute kept.pending
    end

    test "a service account needs comments:read", ctx do
      org = organization_fixture(ctx.owner)
      sa = service_account_fixture(org)
      {:ok, own} = Reviews.create_review(service_account_scope(sa), @files, 0, [], [], [])
      {no_read, _} = service_account_token_fixture(sa, %{scopes: ["reviews:read"]})
      {read, _} = service_account_token_fixture(sa, %{scopes: ["comments:read"]})

      assert no_read
             |> bearer()
             |> get(~p"/api/reviews/#{own.token}/responses")
             |> json_response(403)

      assert [] ==
               read
               |> bearer()
               |> get(~p"/api/reviews/#{own.token}/responses")
               |> json_response(200)
    end
  end

  describe "GET /api/reviews/:token/status" do
    test "returns the round, the latest response and this round's responses", ctx do
      {:ok, mine} =
        Reviews.submit_response(Scope.for_user(ctx.owner), ctx.review, %{
          "state" => "commented",
          "body" => "Summary"
        })

      {:ok, theirs} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{"state" => "approved"})

      conn = get(anon_conn(), ~p"/api/reviews/#{ctx.review.token}/status")
      body = json_response(conn, 200)

      assert [cache_control] = get_resp_header(conn, "cache-control")
      assert cache_control =~ "no-store"
      assert [etag] = get_resp_header(conn, "etag")
      assert String.starts_with?(etag, ~s("))

      assert body["review_round"] == 0

      assert body["latest_response"] == %{
               "id" => theirs.id,
               "state" => "approved",
               "round" => 0,
               "submitted_at" => DateTime.to_iso8601(theirs.submitted_at),
               "author" => "Ana",
               "author_type" => "user",
               "author_user_id" => ctx.reviewer.id,
               "origin" => "web",
               "is_review_owner" => false,
               "author_is_org_member" => false
             }

      assert [
               %{
                 "id" => id1,
                 "is_review_owner" => true,
                 "author_user_id" => owner_id,
                 "author_is_org_member" => true
               },
               %{"id" => id2, "is_review_owner" => false, "author_is_org_member" => false}
             ] = body["responses_in_round"]

      assert {id1, id2, owner_id} == {mine.id, theirs.id, ctx.owner.id}
    end

    test "author_is_org_member on an org review, in status and the responses list", ctx do
      org = organization_fixture(ctx.owner)
      membership_fixture(org, ctx.reviewer)
      outsider = oauth_user_fixture(%{name: "Outsider"})
      sa = service_account_fixture(org)
      {sa_token, _} = service_account_token_fixture(sa)

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      {:ok, member} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), review, %{"state" => "approved"})

      {:ok, stranger} =
        Reviews.submit_response(Scope.for_user(outsider), review, %{"state" => "approved"})

      bot =
        sa_token
        |> bearer()
        |> post(~p"/api/reviews/#{review.token}/responses", %{"state" => "approved"})
        |> json_response(201)

      assert bot["author_is_org_member"] == true

      expected = %{member.id => true, stranger.id => false, bot["id"] => true}

      status =
        sa_token |> bearer() |> get(~p"/api/reviews/#{review.token}/status") |> json_response(200)

      assert Map.new(status["responses_in_round"], &{&1["id"], &1["author_is_org_member"]}) ==
               expected

      assert status["latest_response"]["author_is_org_member"] == true

      list =
        sa_token
        |> bearer()
        |> get(~p"/api/reviews/#{review.token}/responses")
        |> json_response(200)

      assert Map.new(list, &{&1["id"], &1["author_is_org_member"]}) == expected
    end

    test "answers a matching If-None-Match with 304 until a response lands", ctx do
      conn = get(anon_conn(), ~p"/api/reviews/#{ctx.review.token}/status")
      assert %{"latest_response" => nil, "responses_in_round" => []} = json_response(conn, 200)
      [etag] = get_resp_header(conn, "etag")

      not_modified =
        anon_conn()
        |> put_req_header("if-none-match", etag)
        |> get(~p"/api/reviews/#{ctx.review.token}/status")

      assert not_modified.status == 304
      assert not_modified.resp_body == ""
      assert get_resp_header(not_modified, "etag") == [etag]
      assert [cache_control] = get_resp_header(not_modified, "cache-control")
      assert cache_control =~ "no-store"

      # Weak validators and lists match too.
      assert anon_conn()
             |> put_req_header("if-none-match", ~s("other", W/#{etag}))
             |> get(~p"/api/reviews/#{ctx.review.token}/status")
             |> Map.fetch!(:status) == 304

      {:ok, _} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{"state" => "approved"})

      changed =
        anon_conn()
        |> put_req_header("if-none-match", etag)
        |> get(~p"/api/reviews/#{ctx.review.token}/status")

      assert %{"latest_response" => %{"state" => "approved"}} = json_response(changed, 200)
      refute get_resp_header(changed, "etag") == [etag]
    end

    test "has the same access as GET /comments", ctx do
      org = organization_fixture(ctx.owner)

      {:ok, org_review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      # Unlisted personal review: anyone with the link.
      assert anon_conn() |> get(~p"/api/reviews/#{ctx.review.token}/status") |> json_response(200)

      # Org review: members only.
      assert anon_conn() |> get(~p"/api/reviews/#{org_review.token}/status") |> json_response(404)

      assert ctx.reviewer
             |> user_conn()
             |> get(~p"/api/reviews/#{org_review.token}/status")
             |> json_response(404)

      assert ctx.owner
             |> user_conn()
             |> get(~p"/api/reviews/#{org_review.token}/status")
             |> json_response(200)

      # A service account needs reviews:read and its own org.
      sa = service_account_fixture(org)
      {reader, _} = service_account_token_fixture(sa, %{scopes: ["reviews:read"]})
      {writer, _} = service_account_token_fixture(sa, %{scopes: ["comments:write"]})

      assert reader
             |> bearer()
             |> get(~p"/api/reviews/#{org_review.token}/status")
             |> json_response(200)

      assert writer
             |> bearer()
             |> get(~p"/api/reviews/#{org_review.token}/status")
             |> json_response(403)

      assert reader
             |> bearer()
             |> get(~p"/api/reviews/#{ctx.review.token}/status")
             |> json_response(404)
    end

    test "polling is rate limited per review and IP", ctx do
      conn = anon_conn()
      path = ~p"/api/reviews/#{ctx.review.token}/status"

      statuses =
        for _ <- 1..61 do
          %{conn | remote_ip: conn.remote_ip} |> get(path) |> Map.fetch!(:status)
        end

      assert Enum.take(statuses, 60) |> Enum.uniq() == [200]
      assert List.last(statuses) == 429
    end
  end

  describe "responses in share payloads (HTTP)" do
    defp local_response(state) do
      %{
        "external_id" => "resp_local_1",
        "review_round" => 1,
        "state" => state,
        "body" => "done",
        "author_display_name" => "ana",
        "submitted_at" => "2026-12-10T10:00:00Z",
        "comment_external_ids" => ["c_1"]
      }
    end

    # The sharer's own comment: the CLI sends its user_id.
    defp share_comment(user) do
      %{
        "user_id" => user.id,
        "external_id" => "c_1",
        "file" => "plan.md",
        "start_line" => 3,
        "end_line" => 3,
        "body" => "fix"
      }
    end

    test "create and re-share upsert by external_id for the bearer user", ctx do
      created =
        ctx.reviewer
        |> user_conn()
        |> post(~p"/api/reviews", %{
          files: @files,
          comments: [share_comment(ctx.reviewer)],
          responses: [local_response("approved")]
        })
        |> json_response(201)

      token = created["url"] |> String.split("/r/") |> List.last()

      for _ <- 1..2 do
        ctx.reviewer
        |> user_conn()
        |> put(~p"/api/reviews/#{token}", %{
          delete_token: created["delete_token"],
          files: @files,
          responses: [local_response("changes_requested")]
        })
        |> json_response(200)
      end

      assert [
               %{
                 "external_id" => "resp_local_1",
                 "state" => "changes_requested",
                 "origin" => "local",
                 "author" => "Ana",
                 "comment_external_ids" => ["c_1"]
               }
             ] = anon_conn() |> get(~p"/api/reviews/#{token}/responses") |> json_response(200)
    end

    test "an anonymous share drops responses and still succeeds" do
      created =
        anon_conn()
        |> post(~p"/api/reviews", %{files: @files, responses: [local_response("approved")]})
        |> json_response(201)

      token = created["url"] |> String.split("/r/") |> List.last()
      assert [] == anon_conn() |> get(~p"/api/reviews/#{token}/responses") |> json_response(200)
    end
  end
end
