defmodule Crit.ReviewsResponsesTest do
  @moduledoc """
  Responses (a reviewer's verdict on a round) and draft comments: who sees a
  draft, what submitting publishes, the creator and anonymous rules, rounds,
  and responses imported from `crit share` payloads.
  """
  use Crit.DataCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ReviewsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.{Comment, Repo, ReviewResponse, Reviews}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1\nStep 2\nStep 3"}]

  setup do
    owner = oauth_user_fixture(%{name: "Owner"})
    reviewer = oauth_user_fixture(%{name: "Ana"})
    other = oauth_user_fixture(%{name: "Ben"})
    {:ok, review} = Reviews.create_review(Scope.for_user(owner), @files, 0, [], [], [])
    review = Reviews.get_by_token(review.token)

    %{owner: owner, reviewer: reviewer, other: other, review: review}
  end

  defp draft(scope, review, body \\ "draft") do
    {:ok, comment} =
      Reviews.create_comment(scope, review, line_attrs(body), file_path: "plan.md", pending: true)

    comment
  end

  defp line_attrs(body),
    do: %{"start_line" => 3, "end_line" => 3, "body" => body, "scope" => "line"}

  defp bodies(comments), do: comments |> Enum.map(& &1.body) |> Enum.sort()

  describe "drafts" do
    test "a draft is visible only to its author", ctx do
      ana = Scope.for_user(ctx.reviewer)
      draft(ana, ctx.review, "ana's draft")
      comment_fixture(ctx.review, %{"body" => "published"})

      assert bodies(Reviews.list_comments(ctx.review, ana)) == ["ana's draft", "published"]
      assert bodies(Reviews.list_comments(ctx.review, Scope.for_user(ctx.other))) == ["published"]
      assert bodies(Reviews.list_comments(ctx.review, Scope.for_visitor("anon"))) == ["published"]
      # No scope means published only: a caller that forgets one leaks nothing.
      assert bodies(Reviews.list_comments(ctx.review)) == ["published"]
      assert bodies(Reviews.get_by_token(ctx.review.token).comments) == ["published"]

      assert bodies(Reviews.get_by_token(ctx.review.token, ana).comments) == [
               "ana's draft",
               "published"
             ]
    end

    test "a service account's draft is hidden from users", ctx do
      org = organization_fixture(ctx.owner)
      sa = service_account_fixture(org)
      sa_scope = service_account_scope(sa)

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      review = Reviews.get_by_token(review.token)
      draft(sa_scope, review, "bot draft")

      assert bodies(Reviews.list_comments(review, sa_scope)) == ["bot draft"]
      assert Reviews.list_comments(review, Scope.for_user(ctx.owner)) == []
    end

    test "anonymous visitors can't write drafts", ctx do
      assert {:error, :cannot_respond} =
               Reviews.create_comment(
                 Scope.for_visitor("anon", "Anon"),
                 ctx.review,
                 line_attrs("x"),
                 pending: true
               )

      assert Repo.aggregate(Comment, :count) == 0
    end

    test "replying to or resolving someone else's draft is not found", ctx do
      comment = draft(Scope.for_user(ctx.reviewer), ctx.review)

      assert {:error, :not_found} =
               Reviews.create_reply(
                 Scope.for_user(ctx.other),
                 comment.id,
                 %{"body" => "hi"},
                 ctx.review.id
               )

      # Even the review owner, who may resolve any published comment.
      assert {:error, :not_found} =
               Reviews.resolve_comment(Scope.for_user(ctx.owner), comment.id, true, ctx.review.id)

      assert {:ok, reply} =
               Reviews.create_reply(
                 Scope.for_user(ctx.reviewer),
                 comment.id,
                 %{"body" => "me"},
                 ctx.review.id
               )

      assert reply.parent.pending
    end

    test "drafts don't count in review lists", ctx do
      draft(Scope.for_user(ctx.reviewer), ctx.review)
      comment_fixture(ctx.review)

      [summary] = Reviews.list_visible_reviews_with_counts(Scope.for_user(ctx.owner))
      assert summary.comment_count == 1
    end
  end

  describe "submit_response/3" do
    test "publishes the author's drafts together and leaves other drafts alone", ctx do
      ana = Scope.for_user(ctx.reviewer)
      a1 = draft(ana, ctx.review, "one")
      a2 = draft(ana, ctx.review, "two")
      ben_draft = draft(Scope.for_user(ctx.other), ctx.review, "ben")

      assert {:ok, response} =
               Reviews.submit_response(ana, ctx.review, %{"state" => "approved", "body" => " ok "})

      assert response.state == :approved
      assert response.body == "ok"
      assert response.user_id == ctx.reviewer.id
      assert response.review_round == ctx.review.review_round
      assert Enum.sort(Enum.map(response.comments, & &1.id)) == Enum.sort([a1.id, a2.id])

      for id <- [a1.id, a2.id] do
        assert %Comment{pending: false, response_id: rid} = Repo.get!(Comment, id)
        assert rid == response.id
      end

      assert %Comment{pending: true, response_id: nil} = Repo.get!(Comment, ben_draft.id)

      assert bodies(Reviews.list_comments(ctx.review, Scope.for_user(ctx.other))) == [
               "ben",
               "one",
               "two"
             ]
    end

    test "broadcasts the response and the comments it published", ctx do
      Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{ctx.review.token}")
      ana = Scope.for_user(ctx.reviewer)
      d = draft(ana, ctx.review, "one")

      {:ok, response} = Reviews.submit_response(ana, ctx.review, %{state: :changes_requested})

      assert_receive {:response_submitted, %{response: r, comments: [c]}}
      assert r.id == response.id
      assert r.state == "changes_requested"
      assert r.author == "Ana"
      assert r.author_type == "user"
      assert r.comment_ids == [d.id]
      assert c.id == d.id
      refute c.pending
    end

    test "each state can be sent by a reviewer", ctx do
      for state <- ~w(commented approved changes_requested) do
        assert {:ok, %ReviewResponse{state: atom}} =
                 Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{
                   "state" => state,
                   "body" => "Summary"
                 })

        assert Atom.to_string(atom) == state
      end

      assert length(Reviews.list_responses(ctx.review)) == 3
    end

    test "the review's creator can only send commented", ctx do
      owner = Scope.for_user(ctx.owner)
      assert Reviews.allowed_response_states(owner, ctx.review) == [:commented]

      for state <- ~w(approved changes_requested) do
        assert {:error, :state_not_allowed} =
                 Reviews.submit_response(owner, ctx.review, %{
                   "state" => state,
                   "body" => "Summary"
                 })
      end

      assert {:ok, _} =
               Reviews.submit_response(owner, ctx.review, %{
                 "state" => "commented",
                 "body" => "Summary"
               })
    end

    test "a service account can only comment on its own review but may approve others in its org",
         ctx do
      org = organization_fixture(ctx.owner)
      sa = service_account_fixture(org)
      sa_scope = service_account_scope(sa)
      {:ok, own} = Reviews.create_review(sa_scope, @files, 0, [], [], [])

      assert {:error, :state_not_allowed} =
               Reviews.submit_response(sa_scope, own, %{"state" => "approved"})

      assert {:ok, response} =
               Reviews.submit_response(sa_scope, own, %{
                 "state" => "commented",
                 "body" => "Summary"
               })

      assert response.service_account_id == sa.id
      assert Reviews.serialize_response(response).author_type == "service_account"
      assert String.ends_with?(Reviews.serialize_response(response).author, "[bot]")

      {:ok, theirs} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      assert {:ok, _} = Reviews.submit_response(sa_scope, theirs, %{"state" => "approved"})
    end

    test "anonymous callers can't respond", ctx do
      for scope <- [%Scope{}, Scope.for_visitor("anon", "Anon")] do
        assert {:error, :cannot_respond} =
                 Reviews.submit_response(scope, ctx.review, %{
                   "state" => "commented",
                   "body" => "Summary"
                 })
      end

      assert Repo.aggregate(ReviewResponse, :count) == 0
    end

    test "an unknown state is refused", ctx do
      for state <- [nil, "", "lgtm", "APPROVED"] do
        assert {:error, :invalid_state} =
                 Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{
                   "state" => state,
                   "body" => "Summary"
                 })
      end
    end
  end

  describe "submit_response/3 checks there is something to send" do
    test "commented or changes_requested with no body and no drafts is refused", ctx do
      ana = Scope.for_user(ctx.reviewer)

      for state <- ~w(commented changes_requested), body <- [nil, "", "   "] do
        assert {:error, :nothing_to_send} =
                 Reviews.submit_response(ana, ctx.review, %{"state" => state, "body" => body})
      end

      assert Reviews.list_responses(ctx.review) == []
    end

    test "approved needs neither a body nor drafts", ctx do
      assert {:ok, _} =
               Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{
                 "state" => "approved"
               })
    end

    test "a second submit of the same drafts is refused, not sent empty", ctx do
      ana = Scope.for_user(ctx.reviewer)
      draft(ana, ctx.review)

      assert {:ok, _} = Reviews.submit_response(ana, ctx.review, %{"state" => "commented"})

      # A double click or a second tab: the drafts are already published.
      assert {:error, :nothing_to_send} =
               Reviews.submit_response(ana, ctx.review, %{"state" => "commented"})

      assert length(Reviews.list_responses(ctx.review)) == 1
    end
  end

  describe "submit_response/3 and the comment policy" do
    setup ctx do
      ana = Scope.for_user(ctx.reviewer)
      draft(ana, ctx.review, "drafted before comments were turned off")
      ctx.review |> Ecto.Changeset.change(comment_policy: :disallowed) |> Repo.update!()
      %{ana: ana}
    end

    test "drafts are not published once comments are turned off", ctx do
      assert {:error, :comments_disallowed} =
               Reviews.submit_response(ctx.ana, ctx.review, %{
                 "state" => "commented",
                 "body" => "Summary"
               })

      assert [%Comment{pending: true}] = Reviews.list_comments(ctx.review, ctx.ana)
      assert Reviews.list_responses(ctx.review) == []
    end

    test "a verdict without drafts can still be sent", ctx do
      ben = Scope.for_user(ctx.other)
      assert {:ok, _} = Reviews.submit_response(ben, ctx.review, %{"state" => "approved"})
    end
  end

  describe "someone else's draft" do
    test "can't be edited or deleted, not even by an admin of the review's org", ctx do
      org = organization_fixture(ctx.owner)

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      review = Reviews.get_by_token(review.token)
      ana = Scope.for_user(ctx.reviewer)
      membership_fixture(org, ctx.reviewer)
      ana_draft = draft(ana, review, "private")

      admin = org_scope(ctx.owner, org)
      assert {:error, :not_found} = Reviews.delete_comment(admin, ana_draft.id)
      assert {:error, :not_found} = Reviews.update_comment(admin, ana_draft.id, "changed")
      assert Repo.get!(Comment, ana_draft.id).body == "private"

      assert {:ok, _} = Reviews.delete_comment(ana, ana_draft.id)
    end
  end

  describe "add_single_comment/4" do
    test "posts one comment as a commented response and keeps other drafts", ctx do
      ana = Scope.for_user(ctx.reviewer)
      kept = draft(ana, ctx.review, "still a draft")

      assert {:ok, comment, response} =
               Reviews.add_single_comment(ana, ctx.review, line_attrs("now"),
                 file_path: "plan.md"
               )

      assert response.state == :commented
      refute comment.pending
      assert comment.response_id == response.id
      assert Enum.map(response.comments, & &1.id) == [comment.id]
      assert Repo.get!(Comment, kept.id).pending
      assert bodies(Reviews.list_comments(ctx.review, Scope.for_user(ctx.other))) == ["now"]
    end

    test "anonymous visitors can't use it", ctx do
      assert {:error, :cannot_respond} =
               Reviews.add_single_comment(Scope.for_visitor("anon"), ctx.review, line_attrs("x"))
    end
  end

  describe "rounds" do
    test "drafts carry forward to a new round and stay drafts", ctx do
      d = draft(Scope.for_user(ctx.reviewer), ctx.review, "on step 2")
      assert d.start_line == 3

      new_files = [
        %{"path" => "plan.md", "content" => "# Plan\n\nIntro\n\nStep 1\nStep 2\nStep 3"}
      ]

      assert {:ok, :updated, _} =
               Reviews.upsert_review(%Scope{}, ctx.review.token, ctx.review.delete_token, %{
                 "files" => new_files
               })

      moved = Repo.get!(Comment, d.id)
      assert moved.pending
      assert moved.start_line == 5
    end

    test "an explicit comments list replaces published comments but keeps drafts", ctx do
      d = draft(Scope.for_user(ctx.reviewer), ctx.review, "draft")
      comment_fixture(ctx.review, %{"body" => "published"})

      new_files = [
        %{"path" => "plan.md", "content" => "# Plan\n\nIntro\n\nStep 1\nStep 2\nStep 3"}
      ]

      assert {:ok, :updated, _} =
               Reviews.upsert_review(%Scope{}, ctx.review.token, ctx.review.delete_token, %{
                 "files" => new_files,
                 "comments" => []
               })

      assert [%Comment{id: id, pending: true, start_line: 5}] = Repo.all(Comment)
      assert id == d.id
    end

    test "older responses keep their round", ctx do
      ana = Scope.for_user(ctx.reviewer)

      {:ok, first} =
        Reviews.submit_response(ana, ctx.review, %{
          "state" => "changes_requested",
          "body" => "Summary"
        })

      {:ok, :updated, updated} =
        Reviews.upsert_review(%Scope{}, ctx.review.token, ctx.review.delete_token, %{
          "files" => [%{"path" => "plan.md", "content" => "# Plan v2"}]
        })

      {:ok, second} = Reviews.submit_response(ana, ctx.review, %{"state" => "approved"})

      assert first.review_round == ctx.review.review_round
      assert second.review_round == updated.review_round
      assert second.review_round == first.review_round + 1

      assert [%{id: id1, review_round: r1}, %{id: id2, review_round: r2}] =
               Reviews.list_responses(ctx.review)

      assert {id1, r1, id2, r2} == {first.id, first.review_round, second.id, second.review_round}
    end
  end

  describe "review_status/1" do
    test "reports the latest response and the current round's responses", ctx do
      assert Reviews.review_status(ctx.review) == %{
               review_round: ctx.review.review_round,
               latest_response: nil,
               responses_in_round: []
             }

      {:ok, mine} =
        Reviews.submit_response(Scope.for_user(ctx.owner), ctx.review, %{
          "state" => "commented",
          "body" => "Summary"
        })

      {:ok, theirs} =
        Reviews.submit_response(Scope.for_user(ctx.reviewer), ctx.review, %{"state" => "approved"})

      status = Reviews.review_status(ctx.review)

      assert status.latest_response == %{
               id: theirs.id,
               state: "approved",
               round: ctx.review.review_round,
               submitted_at: DateTime.to_iso8601(theirs.submitted_at),
               author: "Ana",
               author_type: "user",
               author_user_id: ctx.reviewer.id,
               origin: "web",
               is_review_owner: false,
               author_is_org_member: false
             }

      assert [%{id: id1, is_review_owner: true}, %{id: id2, is_review_owner: false}] =
               status.responses_in_round

      assert {id1, id2} == {mine.id, theirs.id}
    end
  end

  describe "author_is_org_member" do
    defp respond(scope, review, state) do
      {:ok, r} = Reviews.submit_response(scope, review, %{"state" => state, "body" => "Summary"})
      r
    end

    defp flags(review) do
      review = Reviews.get_by_token(review.token)
      status = Reviews.review_status(review)
      api = Reviews.serialize_responses_for_api(review, Reviews.list_responses(review))

      # Status and the list endpoint agree.
      by_id = Map.new(api, &{&1.id, &1.author_is_org_member})
      for e <- status.responses_in_round, do: assert(by_id[e.id] == e.author_is_org_member)
      assert status.latest_response.author_is_org_member == by_id[status.latest_response.id]

      by_id
    end

    test "on a review without an org, only the owner's responses are true", ctx do
      mine = respond(Scope.for_user(ctx.owner), ctx.review, "commented")
      theirs = respond(Scope.for_user(ctx.reviewer), ctx.review, "approved")

      assert flags(ctx.review) == %{mine.id => true, theirs.id => false}
    end

    test "on an org review: members and the org's service accounts are true", ctx do
      org = organization_fixture(ctx.owner)
      membership_fixture(org, ctx.reviewer)
      sa = service_account_fixture(org)
      other_org = organization_fixture(ctx.other)
      outside_sa = service_account_fixture(other_org)

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      member = respond(Scope.for_user(ctx.reviewer), review, "approved")
      outsider = respond(Scope.for_user(ctx.other), review, "changes_requested")
      bot = respond(service_account_scope(sa), review, "approved")
      foreign_bot = respond(service_account_scope(outside_sa), review, "approved")

      assert flags(review) == %{
               member.id => true,
               outsider.id => false,
               bot.id => true,
               foreign_bot.id => false
             }

      assert Reviews.author_is_org_member?(review, Reviews.list_responses(review) |> hd())
    end

    test "a member who leaves the org reads false afterwards", ctx do
      org = organization_fixture(ctx.owner)
      membership_fixture(org, ctx.reviewer)

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.owner), @files, 0, [], [], org: org.slug)

      response = respond(Scope.for_user(ctx.reviewer), review, "approved")
      assert flags(review) == %{response.id => true}

      {:ok, _} = Crit.Organizations.leave_organization(org_scope(ctx.reviewer, org), org)
      assert flags(review) == %{response.id => false}
    end
  end

  describe "responses in share payloads" do
    defp payload_response(attrs \\ %{}) do
      Map.merge(
        %{
          "external_id" => "resp_1",
          "review_round" => 2,
          "state" => "approved",
          "body" => "looks good",
          "author_display_name" => "spoofed name",
          "submitted_at" => "2026-12-10T10:00:00Z",
          "comment_external_ids" => ["c_1"]
        },
        attrs
      )
    end

    defp payload_comment(external_id, body) do
      %{
        "external_id" => external_id,
        "file" => "plan.md",
        "start_line" => 3,
        "end_line" => 3,
        "body" => body
      }
    end

    test "a future submitted_at and a round the review hasn't reached are clamped", ctx do
      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.reviewer), @files, 1, [], [],
          responses: [
            payload_response(%{"submitted_at" => "2999-01-01T00:00:00Z", "review_round" => 7})
          ]
        )

      assert [response] = Reviews.list_responses(review)
      assert response.review_round == 1
      assert DateTime.compare(response.submitted_at, DateTime.utc_now()) != :gt
    end

    test "only as many as the comment limit are imported", ctx do
      limit = Crit.Settings.get().max_comments_per_review

      responses =
        for n <- 1..(limit + 5), do: payload_response(%{"external_id" => "resp_#{n}"})

      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.reviewer), @files, 2, [], [],
          responses: responses
        )

      assert length(Reviews.list_responses(review)) == limit
    end

    test "are imported for the bearer user with origin local, linked to their comments", ctx do
      ana = Scope.for_user(ctx.reviewer)

      {:ok, review} =
        Reviews.create_review(
          ana,
          @files,
          2,
          [Map.put(payload_comment("c_1", "fix"), "user_id", ctx.reviewer.id)],
          [],
          responses: [payload_response()]
        )

      assert [response] = Reviews.list_responses(review)
      assert response.user_id == ctx.reviewer.id
      assert response.origin == "local"
      assert response.external_id == "resp_1"
      assert response.state == :approved
      assert response.review_round == 2
      assert response.submitted_at == ~U[2026-12-10 10:00:00.000000Z]

      serialized = Reviews.serialize_response(response)
      assert serialized.author == "Ana"
      assert serialized.comment_external_ids == ["c_1"]

      # Payload comments are never drafts.
      assert [%Comment{pending: false}] = Repo.all(Comment)
    end

    test "only link the importing user's own comments", ctx do
      owner = Scope.for_user(ctx.owner)
      ana = Scope.for_user(ctx.reviewer)

      # The owner's published comment and an anonymous one, both with
      # external ids Ana's payload will name.
      {:ok, review} =
        Reviews.create_review(
          owner,
          @files,
          0,
          [
            Map.put(payload_comment("c_owner", "owner's"), "user_id", ctx.owner.id),
            payload_comment("c_anon", "anon")
          ],
          []
        )

      [owner_comment] = Repo.all(from c in Comment, where: c.external_id == "c_owner")

      {:ok, owner_response} =
        Reviews.submit_response(owner, review, %{"state" => "commented", "body" => "Summary"})

      Repo.update_all(from(c in Comment, where: c.id == ^owner_comment.id),
        set: [response_id: owner_response.id]
      )

      assert {:ok, _, _} =
               Reviews.upsert_review(ana, review.token, review.delete_token, %{
                 "files" => @files,
                 "responses" => [
                   payload_response(%{"comment_external_ids" => ["c_owner", "c_anon"]})
                 ]
               })

      [imported] = Enum.filter(Reviews.list_responses(review), &(&1.user_id == ctx.reviewer.id))
      assert Reviews.serialize_response(imported).comment_external_ids == []

      by_ext = Repo.all(Comment) |> Map.new(&{&1.external_id, &1.response_id})
      assert by_ext["c_owner"] == owner_response.id
      assert by_ext["c_anon"] == nil
    end

    test "re-sharing the same response is idempotent and updates it", ctx do
      ana = Scope.for_user(ctx.reviewer)

      {:ok, review} =
        Reviews.create_review(ana, @files, 0, [], [], responses: [payload_response()])

      for state <- ["approved", "changes_requested"] do
        assert {:ok, _, _} =
                 Reviews.upsert_review(ana, review.token, review.delete_token, %{
                   "files" => @files,
                   "responses" => [payload_response(%{"state" => state})]
                 })
      end

      assert [%ReviewResponse{state: :changes_requested}] = Reviews.list_responses(review)
    end

    test "a missing responses key keeps stored responses", ctx do
      ana = Scope.for_user(ctx.reviewer)

      {:ok, review} =
        Reviews.create_review(ana, @files, 0, [], [], responses: [payload_response()])

      assert {:ok, _, _} =
               Reviews.upsert_review(ana, review.token, review.delete_token, %{
                 "files" => [%{"path" => "plan.md", "content" => "changed"}],
                 "comments" => []
               })

      assert [%ReviewResponse{external_id: "resp_1"}] = Reviews.list_responses(review)
    end

    test "are dropped without a bearer user", _ctx do
      {:ok, review} =
        Reviews.create_review(Scope.for_visitor("anon", "ana"), @files, 0, [], [],
          responses: [payload_response()]
        )

      assert Reviews.list_responses(review) == []

      assert {:ok, _, _} =
               Reviews.upsert_review(%Scope{}, review.token, review.delete_token, %{
                 "files" => @files,
                 "responses" => [payload_response()]
               })

      assert Reviews.list_responses(review) == []
    end

    test "can't take over another user's response by reusing its external_id", ctx do
      {:ok, review} =
        Reviews.create_review(Scope.for_user(ctx.reviewer), @files, 0, [], [],
          responses: [payload_response(%{"state" => "approved"})]
        )

      assert {:ok, _, _} =
               Reviews.upsert_review(
                 Scope.for_user(ctx.other),
                 review.token,
                 review.delete_token,
                 %{
                   "files" => @files,
                   "responses" => [payload_response(%{"state" => "changes_requested"})]
                 }
               )

      assert [%ReviewResponse{state: :approved, user_id: user_id}] =
               Reviews.list_responses(review)

      assert user_id == ctx.reviewer.id
    end

    test "malformed entries are skipped without failing the share", ctx do
      ana = Scope.for_user(ctx.reviewer)

      {:ok, review} =
        Reviews.create_review(ana, @files, 0, [], [],
          responses: [
            %{"state" => "approved"},
            payload_response(%{"external_id" => "bad", "state" => "lgtm"}),
            "not a map",
            payload_response(%{"external_id" => "good"})
          ]
        )

      assert [%ReviewResponse{external_id: "good"}] = Reviews.list_responses(review)
    end

    test "an old-CLI payload without responses works as before", ctx do
      {:ok, review} =
        Reviews.create_review(
          Scope.for_user(ctx.reviewer),
          @files,
          0,
          [payload_comment("c_1", "x")],
          [],
          []
        )

      assert {:ok, _, _} =
               Reviews.upsert_review(
                 Scope.for_user(ctx.reviewer),
                 review.token,
                 review.delete_token,
                 %{
                   "files" => @files,
                   "comments" => [payload_comment("c_1", "x")]
                 }
               )

      assert Reviews.list_responses(review) == []
      assert [%Comment{external_id: "c_1", pending: false}] = Repo.all(Comment)
    end

    test "a re-shared comment keeps the response it was submitted with", ctx do
      ana = Scope.for_user(ctx.reviewer)
      own = &Map.put(&1, "user_id", ctx.reviewer.id)

      {:ok, review} =
        Reviews.create_review(ana, @files, 0, [own.(payload_comment("c_1", "fix"))], [],
          responses: [payload_response()]
        )

      [response] = Reviews.list_responses(review)

      assert {:ok, _, _} =
               Reviews.upsert_review(ana, review.token, review.delete_token, %{
                 "files" => @files,
                 "comments" => [own.(payload_comment("c_1", "fix, edited"))]
               })

      assert [%Comment{body: "fix, edited", response_id: rid}] = Repo.all(Comment)
      assert rid == response.id
    end
  end
end
