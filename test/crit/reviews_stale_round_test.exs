defmodule Crit.ReviewsStaleRoundTest do
  use Crit.DataCase, async: true

  alias Crit.Accounts.Scope
  alias Crit.Reviews

  defp scope, do: Scope.for_visitor("stale-#{System.unique_integer([:positive])}", nil)

  # A review at round 1, then re-shared with the first line removed (round 2).
  # `stale` is the copy a page loaded before the re-share.
  setup do
    owner = scope()

    {:ok, stale} =
      Reviews.create_review(
        owner,
        [%{"path" => "a.md", "content" => "one\ntwo\nthree"}],
        1,
        [],
        []
      )

    {:ok, :updated, _} =
      Reviews.upsert_review(owner, stale.token, stale.delete_token, %{
        "files" => [%{"path" => "a.md", "content" => "two\nthree"}]
      })

    %{stale: stale}
  end

  defp line_attrs(line),
    do: %{"start_line" => line, "end_line" => line, "body" => "note", "scope" => "line"}

  test "a line comment picked in an older round is rejected and not saved", %{stale: stale} do
    assert {:error, :stale_round} =
             Reviews.create_comment(scope(), stale, line_attrs(2),
               file_path: "a.md",
               rendered_round: 1
             )

    assert Reviews.list_comments(stale) == []
  end

  test "a line comment on the current round saves with that round and its anchor",
       %{stale: stale} do
    assert {:ok, comment} =
             Reviews.create_comment(scope(), stale, line_attrs(1),
               file_path: "a.md",
               rendered_round: 2
             )

    assert comment.review_round == 2
    # Anchor text comes from round 2, not the stale copy's round 1.
    assert comment.anchor == "two"
  end

  test "file and review comments from an older round are still saved", %{stale: stale} do
    for comment_scope <- ["file", "review"] do
      attrs = %{"body" => "general", "scope" => comment_scope}

      assert {:ok, comment} =
               Reviews.create_comment(scope(), stale, attrs,
                 file_path: "a.md",
                 rendered_round: 1
               )

      assert comment.review_round == 2
    end
  end

  test "a preview comment with a DOM anchor from an older round is still saved",
       %{stale: stale} do
    anchor = %{"pathname" => "/", "css_selector" => "body > p:nth-of-type(1)"}

    # Preview mode sends file scope; a line-scoped one with a DOM anchor is
    # exempt too, since its position comes from the anchor, not line numbers.
    for attrs <- [
          %{"body" => "pin", "scope" => "file", "dom_anchor" => anchor},
          Map.put(line_attrs(1), "dom_anchor", anchor)
        ] do
      assert {:ok, comment} =
               Reviews.create_comment(scope(), stale, attrs, file_path: "a.md", rendered_round: 1)

      assert comment.review_round == 2
    end
  end

  test "without a rendered round the comment saves against the current round",
       %{stale: stale} do
    assert {:ok, comment} =
             Reviews.create_comment(scope(), stale, line_attrs(1), file_path: "a.md")

    assert comment.review_round == 2
  end

  test "upsert with new content broadcasts the new round" do
    owner = scope()

    {:ok, review} =
      Reviews.create_review(owner, [%{"path" => "b.md", "content" => "x"}], 1, [], [])

    Phoenix.PubSub.subscribe(Crit.PubSub, "review:#{review.token}")

    {:ok, :updated, _} =
      Reviews.upsert_review(owner, review.token, review.delete_token, %{
        "files" => [%{"path" => "b.md", "content" => "y"}]
      })

    review_id = review.id
    assert_receive {:round_changed, ^review_id, 2}

    {:ok, :no_changes, _} =
      Reviews.upsert_review(owner, review.token, review.delete_token, %{
        "files" => [%{"path" => "b.md", "content" => "y"}]
      })

    refute_receive {:round_changed, _, _}
  end
end
