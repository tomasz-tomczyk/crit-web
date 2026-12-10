defmodule CritWeb.SeedRoutesCompiledOutTest do
  @moduledoc """
  The seed endpoints must not exist in `:prod`. The test env can't compile
  the prod router, so this checks the source: every seed route, and the
  modules behind them, sit inside an `if Mix.env() in [:test, :dev]` block.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  defp quoted(path), do: @root |> Path.join(path) |> File.read!() |> Code.string_to_quoted!()

  # True for `if Mix.env() in [:test, :dev] do ... end` (either order).
  defp dev_test_guard?(
         {:if, _, [{:in, _, [{{:., _, [{:__aliases__, _, [:Mix]}, :env]}, _, []}, envs]} | _]}
       ),
       do: Enum.sort(envs) == [:dev, :test]

  defp dev_test_guard?(_), do: false

  # Route paths found in `ast`, each with whether it sits under the guard.
  defp routes(ast) do
    {_, acc} = walk(ast, false, [])
    acc
  end

  defp walk(node, guarded, acc) do
    guarded = guarded or dev_test_guard?(node)

    acc =
      case node do
        {verb, _, [path | _]} when verb in [:get, :post, :put, :delete] and is_binary(path) ->
          [{path, guarded} | acc]

        _ ->
          acc
      end

    children =
      case node do
        {_, _, args} when is_list(args) -> args
        list when is_list(list) -> list
        {a, b} -> [a, b]
        _ -> []
      end

    Enum.reduce(children, {node, acc}, fn child, {n, acc} ->
      {_, acc} = walk(child, guarded, acc)
      {n, acc}
    end)
  end

  test "every seed and test-only route is inside the dev/test guard" do
    seed_routes =
      "lib/crit_web/router.ex"
      |> quoted()
      |> routes()
      |> Enum.filter(fn {path, _} ->
        String.contains?(path, "seed") or String.starts_with?(path, "/test/") or
          String.contains?(path, "test-notifications") or path == "/login-as/:user_id"
      end)

    assert length(seed_routes) >= 17
    assert Enum.reject(seed_routes, fn {_, guarded} -> guarded end) == []
  end

  test "the seed modules are compiled only in dev and test" do
    for path <- ["lib/crit/test_seeds.ex", "lib/crit_web/controllers/seed_controller.ex"] do
      assert dev_test_guard?(quoted(path)),
             "#{path} must be wrapped in `if Mix.env() in [:test, :dev]`"
    end
  end
end
