defmodule CritWeb.BotAttributionWebTest do
  @moduledoc """
  How a service account shows up on the web: the "[bot]" name and
  `author_type` in the API and exports, the bot marker in org review lists,
  and the "[bot]" suffix being refused to people.
  """
  use CritWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.{Accounts, Reviews, User}

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1"}]

  setup do
    alice = oauth_user_fixture(%{"name" => "Alice"})
    org = organization_fixture(alice)
    sa = service_account_fixture(org, %{"name" => "ci-agent"})
    {token, _} = service_account_token_fixture(sa)

    comment = %{
      "file" => "plan.md",
      "start_line" => 3,
      "end_line" => 3,
      "body" => "from the bot",
      "external_id" => "c1",
      "author" => "Pretend Person"
    }

    {:ok, review} =
      Reviews.create_review(service_account_scope(sa), @files, 1, [comment], [])

    %{alice: alice, org: org, sa: sa, token: token, review: review}
  end

  defp anon_conn do
    %{build_conn() | remote_ip: {10, :rand.uniform(250), :rand.uniform(250), :rand.uniform(250)}}
  end

  defp member_conn(user), do: anon_conn() |> init_test_session(%{user_id: user.id})

  describe "API" do
    test "GET /comments adds author_type and keeps the [bot] name", %{
      token: token,
      review: review
    } do
      [comment] =
        anon_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> get(~p"/api/reviews/#{review.token}/comments")
        |> json_response(200)

      assert comment["author_display_name"] == "ci-agent[bot]"
      assert comment["author_type"] == "service_account"
      assert comment["user_id"] == nil
    end

    test "export shows the [bot] name and author_type", %{token: token, review: review} do
      body =
        anon_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> get(~p"/api/export/#{review.token}/comments")
        |> json_response(200)

      [comment] = body["files"]["plan.md"]["comments"]
      assert comment["author"] == "ci-agent[bot]"
      assert comment["author_type"] == "service_account"

      markdown =
        anon_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> get(~p"/api/export/#{review.token}/review")
        |> response(200)

      assert markdown =~ "ci-agent[bot]"
    end
  end

  describe "org review lists" do
    test "the reviews table marks the service account's review", %{alice: alice, org: org} do
      {:ok, _} =
        Reviews.create_review(Accounts.Scope.for_user(alice), @files, 0, [], [],
          org: org.slug,
          visibility: :organization
        )

      {:ok, view, _html} = live(member_conn(alice), ~p"/orgs/#{org.slug}/reviews")

      assert_bot_author(view)
      assert view |> element("#reviews-table") |> render() |> count_badges() == 1
    end

    test "the org overview marks the service account's review", %{alice: alice, org: org} do
      {:ok, view, _html} = live(member_conn(alice), ~p"/orgs/#{org.slug}")

      assert_bot_author(view)
    end
  end

  describe "[bot] names are refused to people" do
    test "POST /set-name rejects a [bot] name", %{conn: _conn} do
      conn =
        anon_conn()
        |> init_test_session(%{"identity" => Ecto.UUID.generate()})
        |> post(~p"/set-name", %{"name" => "Helper [BOT]  "})

      assert json_response(conn, 422)["error"] =~ "[bot]"
    end

    test "a user can't take a [bot] name in their profile or at sign-up", %{alice: alice} do
      changeset = User.profile_changeset(alice, %{"name" => "alice[bot]"})
      assert %{name: ["can't end in [bot]"]} = Crit.DataCase.errors_on(changeset)

      changeset =
        User.registration_changeset(%User{}, %{
          "email" => "bot@example.com",
          "password" => "a long enough password",
          "name" => "mallory[Bot]"
        })

      assert %{name: ["can't end in [bot]"]} = Crit.DataCase.errors_on(changeset)
      assert User.profile_changeset(alice, %{"name" => "Alice"}).valid?
    end
  end

  # GitHub style: the name without "[bot]", an outlined "bot" label read as
  # "service account", and the full name in the title.
  defp assert_bot_author(view) do
    selector = ~s([data-role=bot-author][title="ci-agent[bot] · service account"])
    html = view |> element(selector) |> render()
    doc = LazyHTML.from_fragment(html)

    assert doc |> LazyHTML.query("[data-role=bot-badge] [aria-hidden=true]") |> LazyHTML.text() ==
             "bot"

    assert doc |> LazyHTML.query("[data-role=bot-badge] .sr-only") |> LazyHTML.text() ==
             "service account"

    refute doc |> LazyHTML.query(".truncate") |> LazyHTML.text() =~ "[bot]"
    assert doc |> LazyHTML.query(".truncate") |> LazyHTML.text() == "ci-agent"
  end

  defp count_badges(html) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-role=bot-badge]") |> Enum.count()
  end
end
