defmodule CritWeb.ServiceAccountRouteGateTest do
  @moduledoc """
  Router-wide checks for service-account tokens:

    * every `/api` route a service token can reach is gated by
      `CritWeb.Plugs.RequireTokenScope`, so a token without the scope the
      route needs gets a 403 (deny by default also holds for new routes);
    * browser routes never resolve a `crit_sa_` token.
  """
  use CritWeb.ConnCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.Reviews

  # /api routes whose pipeline resolves no bearer token, so a service
  # account never reaches them as itself. A new /api route must either be
  # gated (and pass the test below) or be listed here on purpose.
  @no_bearer_auth [
    {:post, "/api/device/code"},
    {:post, "/api/device/token"},
    {:get, "/api/share-policy"}
  ]

  # Routes every service token may call, whatever its scopes.
  @open_to_every_token [
    {:get, "/api/auth/whoami"},
    {:get, "/api/auth/orgs"}
  ]

  @files [%{"path" => "plan.md", "content" => "# Plan\n\nStep 1"}]

  setup do
    admin = oauth_user_fixture()
    org = organization_fixture(admin)
    sa = service_account_fixture(org)

    single_scope_tokens =
      for scope <- all_token_scopes() do
        {token, _} = service_account_token_fixture(sa, %{scopes: [scope]})
        {scope, token}
      end

    %{admin: admin, org: org, sa: sa, single_scope_tokens: single_scope_tokens}
  end

  # A fresh IP per request: the per-IP limits (writes, unknown-token 404s)
  # are not disabled in tests and 127.0.0.1 is shared by the whole suite.
  defp sa_conn(token) do
    %{build_conn() | remote_ip: {10, :rand.uniform(250), :rand.uniform(250), :rand.uniform(250)}}
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp api_conn(token), do: token |> sa_conn() |> put_req_header("accept", "application/json")

  defp service_account_routes do
    CritWeb.Router.__routes__()
    |> Enum.filter(fn route ->
      String.starts_with?(route.path, "/api") and route.verb != :options and
        {route.verb, route.path} not in @no_bearer_auth and not seed_route?(route)
    end)
  end

  # Dev/test-only seed routes (compiled out of prod, no bearer auth).
  defp seed_route?(route) do
    route.path =~ ~r{/seed-|/test-notifications$|^/api/test/}
  end

  defp fill_params(path) do
    String.replace(path, ~r/:[a-z_]+|\*[a-z_]+/, fn _ -> "gate-test-placeholder" end)
  end

  defp refused?(conn) do
    conn.status == 403 and
      Jason.decode!(conn.resp_body)["error"] in [
        "insufficient_scope",
        "not_allowed_for_service_accounts"
      ]
  end

  test "the walk finds the service-account routes" do
    paths = Enum.map(service_account_routes(), &{&1.verb, &1.path})

    assert {:post, "/api/reviews"} in paths
    assert {:get, "/api/reviews/:token/comments"} in paths
    assert {:get, "/api/auth/whoami"} in paths
  end

  test "every /api route refuses a service token that lacks the scope it needs", %{
    single_scope_tokens: tokens
  } do
    for route <- service_account_routes(),
        {route.verb, route.path} not in @open_to_every_token do
      path = fill_params(route.path)

      refused_by =
        for {scope, token} <- tokens,
            refused?(dispatch(api_conn(token), @endpoint, route.verb, path, %{})),
            do: scope

      # Each route needs at least one scope, so at most one single-scope
      # token gets past the gate; a route with no RequireTokenScope plug, or
      # one that maps its action to [], lets all of them through.
      assert length(refused_by) >= length(tokens) - 1,
             "#{route.verb |> to_string() |> String.upcase()} #{route.path} " <>
               "(#{inspect(route.plug)}.#{route.plug_opts}) is not gated by " <>
               "RequireTokenScope; only #{inspect(refused_by)} were refused"
    end
  end

  test "routes open to every token are still service-account aware", %{
    single_scope_tokens: tokens
  } do
    for {verb, path} <- @open_to_every_token, {_scope, token} <- tokens do
      conn = dispatch(api_conn(token), @endpoint, verb, path, %{})
      assert conn.status == 200, "#{verb} #{path} returned #{conn.status}"
    end
  end

  describe "browser routes ignore service tokens" do
    setup %{admin: admin, org: org, sa: sa} do
      {:ok, review} =
        Reviews.create_review(Scope.for_user(admin), @files, 0, [], [],
          org: org.slug,
          visibility: :organization
        )

      {token, _} = service_account_token_fixture(sa)
      %{review: review, token: token}
    end

    test "the token does not open an org review's raw file", %{review: review, token: token} do
      # The same token reads it through the API.
      assert sa_conn(token)
             |> get(~p"/api/reviews/#{review.token}/document")
             |> json_response(200)

      conn = sa_conn(token) |> get(~p"/r/#{review.token}/raw/plan.md")
      refute conn.status == 200
      refute conn.resp_body =~ "Step 1"
    end

    test "the token does not open an org review page", %{review: review, token: token} do
      conn =
        sa_conn(token) |> put_req_header("accept", "text/html") |> get(~p"/r/#{review.token}")

      refute conn.status == 200
    end

    test "the token does not sign anyone in", %{token: token} do
      conn = sa_conn(token) |> put_req_header("accept", "text/html") |> get(~p"/dashboard")
      assert redirected_to(conn) =~ "/auth/login"
    end
  end
end
