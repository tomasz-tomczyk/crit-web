defmodule CritWeb.E2EEnvThrottleTest do
  @moduledoc """
  The E2E env var is read only by config/test.exs at boot. Setting it on a
  running server must not switch any API throttle off. Changes the OS env,
  so it runs alone (async: false).
  """
  use CritWeb.ConnCase, async: false

  import Crit.AccountsFixtures

  alias Crit.Accounts.Scope
  alias Crit.Reviews

  @files [%{"path" => "plan.md", "content" => "# Plan"}]

  setup do
    System.put_env("E2E", "true")
    on_exit(fn -> System.delete_env("E2E") end)
    :ok
  end

  defp ip_conn do
    %{build_conn() | remote_ip: {10, 94, :rand.uniform(250), :rand.uniform(250)}}
  end

  test "status polling stays rate limited" do
    {:ok, review} = Reviews.create_review(Scope.for_user(oauth_user_fixture()), @files, 0, [], [])
    conn = ip_conn()

    statuses =
      for _ <- 1..61 do
        conn |> recycle() |> get(~p"/api/reviews/#{review.token}/status") |> Map.fetch!(:status)
      end

    assert List.last(statuses) == 429
  end

  test "unknown review tokens stay rate limited" do
    ip = {10, 95, :rand.uniform(250), :rand.uniform(250)}

    statuses =
      for _ <- 1..11 do
        %{build_conn() | remote_ip: ip}
        |> get(~p"/api/reviews/no-such-token/comments")
        |> Map.fetch!(:status)
      end

    assert List.last(statuses) == 429
  end
end
