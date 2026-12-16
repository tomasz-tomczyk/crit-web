defmodule CritWeb.ServiceAccountAuthModesTest do
  @moduledoc """
  Bad service tokens across deployment modes, plus the token-keyed rate
  limits. Changes app env, so it runs alone (async: false).
  """
  use CritWeb.ConnCase, async: false

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.ServiceAccounts

  @files [%{"path" => "plan.md", "content" => "# Plan"}]

  setup do
    admin = oauth_user_fixture()
    org = organization_fixture(admin)
    sa = service_account_fixture(org)

    {expired, expired_record} = service_account_token_fixture(sa)
    set_token_expiry(expired_record, DateTime.add(DateTime.utc_now(), -1, :second))

    {revoked, revoked_record} = service_account_token_fixture(sa)
    {:ok, _} = ServiceAccounts.revoke_token(org_admin_scope(org), revoked_record.id)

    orig_selfhosted = Application.get_env(:crit, :selfhosted)
    orig_provider = Application.get_env(:crit, :oauth_provider)

    on_exit(fn ->
      restore(:selfhosted, orig_selfhosted)
      restore(:oauth_provider, orig_provider)
    end)

    %{
      sa: sa,
      bad_tokens: [
        {expired, "token expired"},
        {revoked, "token revoked"},
        {"crit_sa_malformed", "invalid token"},
        {"crit_sa_", "invalid token"}
      ]
    }
  end

  defp restore(key, nil), do: Application.delete_env(:crit, key)
  defp restore(key, value), do: Application.put_env(:crit, key, value)

  defp put_mode(:hosted), do: Application.put_env(:crit, :selfhosted, false)

  defp put_mode(:selfhosted_oauth) do
    Application.put_env(:crit, :selfhosted, true)
    Application.put_env(:crit, :oauth_provider, "github")
  end

  defp put_mode(:selfhosted_no_oauth) do
    Application.put_env(:crit, :selfhosted, true)
    Application.delete_env(:crit, :oauth_provider)
  end

  defp ip_conn(ip \\ nil) do
    %{build_conn() | remote_ip: ip || {10, :rand.uniform(250), :rand.uniform(250), 1}}
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  for mode <- [:hosted, :selfhosted_oauth, :selfhosted_no_oauth] do
    test "expired, revoked and malformed service tokens get 401 on #{mode}", %{
      bad_tokens: bad_tokens
    } do
      put_mode(unquote(mode))

      for {token, message} <- bad_tokens do
        # Optional-auth /api pipeline: never falls back to anonymous.
        conn = ip_conn() |> bearer(token) |> post(~p"/api/reviews", %{"files" => @files})
        assert %{"error" => ^message} = json_response(conn, 401)

        # Bearer-only /api/auth pipeline.
        conn = ip_conn() |> bearer(token) |> get(~p"/api/auth/whoami")
        assert %{"error" => ^message} = json_response(conn, 401)
      end
    end
  end

  # Each way a client might spell the header. None may fall back to anonymous.
  defp header_forms(token) do
    [
      {"Bearer", "Bearer #{token}"},
      {"lowercase scheme", "bearer #{token}"},
      {"uppercase scheme", "BEARER #{token}"},
      {"extra whitespace", "  Bearer \t #{token}  "},
      {"non-bearer scheme", "Token #{token}"},
      {"no scheme", token}
    ]
  end

  for mode <- [:hosted, :selfhosted_oauth, :selfhosted_no_oauth] do
    test "a revoked service token in any header form gets 401 on #{mode}", %{
      bad_tokens: bad_tokens
    } do
      put_mode(unquote(mode))
      {revoked, _} = Enum.find(bad_tokens, fn {_, msg} -> msg == "token revoked" end)

      for {label, header} <- header_forms(revoked) do
        conn =
          ip_conn()
          |> put_req_header("authorization", header)
          |> post(~p"/api/reviews", %{"files" => @files})

        assert conn.status == 401, "#{label} on /api/reviews got #{conn.status}"

        conn = ip_conn() |> put_req_header("authorization", header) |> get(~p"/api/auth/whoami")
        assert conn.status == 401, "#{label} on /api/auth/whoami got #{conn.status}"
      end
    end

    test "a valid service token with a lowercase or uppercase scheme works on #{mode}", %{
      sa: sa
    } do
      put_mode(unquote(mode))
      {token, _} = service_account_token_fixture(sa)

      for header <- ["bearer #{token}", "BEARER #{token}", "Bearer  #{token}"] do
        conn =
          ip_conn()
          |> put_req_header("authorization", header)
          |> post(~p"/api/reviews", %{"files" => @files})

        assert json_response(conn, 201)

        conn = ip_conn() |> put_req_header("authorization", header) |> get(~p"/api/auth/whoami")
        assert %{"type" => "service_account"} = json_response(conn, 200)
      end
    end

    test "two Authorization headers get 401 on #{mode}", %{sa: sa, bad_tokens: bad_tokens} do
      put_mode(unquote(mode))
      {valid, _} = service_account_token_fixture(sa)
      {revoked, _} = Enum.find(bad_tokens, fn {_, msg} -> msg == "token revoked" end)

      pairs = [
        {valid, valid},
        {valid, revoked},
        {revoked, valid},
        {"crit_not-a-real-user-token", valid}
      ]

      for {first, second} <- pairs do
        headers = [{"authorization", "Bearer " <> first}, {"authorization", "Bearer " <> second}]

        conn =
          ip_conn()
          |> prepend_req_headers(headers)
          |> post(~p"/api/reviews", %{"files" => @files})

        assert %{"error" => "multiple authorization headers"} = json_response(conn, 401)

        conn = ip_conn() |> prepend_req_headers(headers) |> get(~p"/api/auth/whoami")
        assert %{"error" => "multiple authorization headers"} = json_response(conn, 401)
      end
    end
  end

  test "a bad user token on hosted still falls through as anonymous" do
    put_mode(:hosted)

    conn =
      ip_conn()
      |> bearer("crit_not-a-real-user-token")
      |> post(~p"/api/reviews", %{"files" => @files})

    assert json_response(conn, 201)
  end

  test "a valid service token works on every mode", %{sa: sa} do
    {token, _} = service_account_token_fixture(sa)

    for mode <- [:hosted, :selfhosted_oauth, :selfhosted_no_oauth] do
      put_mode(mode)
      conn = ip_conn() |> bearer(token) |> post(~p"/api/reviews", %{"files" => @files})
      assert json_response(conn, 201)
    end
  end

  describe "rate limits" do
    setup do
      on_exit(fn ->
        Application.put_env(:crit, CritWeb.BearerAuth, failure_throttle_disabled: true)
        Application.put_env(:crit, CritWeb.Plugs.RateLimit, disabled: true)
      end)

      :ok
    end

    test "repeated bad tokens from one IP are throttled with 429" do
      Application.put_env(:crit, CritWeb.BearerAuth, failure_throttle_disabled: false)
      ip = {10, 99, :rand.uniform(250), :rand.uniform(250)}

      statuses =
        for _ <- 1..31 do
          (ip_conn(ip) |> bearer("crit_sa_guess") |> get(~p"/api/auth/whoami")).status
        end

      assert Enum.take(statuses, 30) == List.duplicate(401, 30)
      assert List.last(statuses) == 429
    end

    test "the E2E env var does not switch the bad-token throttle off" do
      Application.put_env(:crit, CritWeb.BearerAuth, failure_throttle_disabled: false)
      System.put_env("E2E", "true")
      on_exit(fn -> System.delete_env("E2E") end)
      ip = {10, 95, :rand.uniform(250), :rand.uniform(250)}

      statuses =
        for _ <- 1..31 do
          (ip_conn(ip) |> bearer("crit_sa_guess") |> get(~p"/api/auth/whoami")).status
        end

      assert List.last(statuses) == 429
    end

    test "made-up service tokens do not dodge the per-IP limit on browser routes" do
      Application.put_env(:crit, :selfhosted, false)
      Application.put_env(:crit, CritWeb.Plugs.RateLimit, disabled: false)
      ip = {10, 97, :rand.uniform(250), :rand.uniform(250)}

      # The newsletter bucket allows 5 POSTs a minute per caller.
      statuses =
        for n <- 1..6 do
          ip_conn(ip)
          |> bearer("crit_sa_guess_#{n}_#{System.unique_integer([:positive])}")
          |> post(~p"/newsletter/subscribe", newsletter: %{email: "invalid"})
          |> Map.fetch!(:status)
        end

      assert Enum.take(statuses, 5) == List.duplicate(422, 5)
      assert List.last(statuses) == 429
    end

    test "service tokens are limited per token, not per shared IP", %{sa: sa} do
      Application.put_env(:crit, CritWeb.Plugs.RateLimit, disabled: false)
      {token_a, _} = service_account_token_fixture(sa)
      {token_b, _} = service_account_token_fixture(sa)
      ip = {10, 98, :rand.uniform(250), :rand.uniform(250)}

      # The /api/auth pipeline allows 180 requests a minute per caller.
      for _ <- 1..180 do
        assert (ip_conn(ip) |> bearer(token_a) |> get(~p"/api/auth/whoami")).status == 200
      end

      assert (ip_conn(ip) |> bearer(token_a) |> get(~p"/api/auth/whoami")).status == 429
      assert (ip_conn(ip) |> bearer(token_b) |> get(~p"/api/auth/whoami")).status == 200
    end
  end
end
