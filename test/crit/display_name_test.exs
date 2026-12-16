defmodule Crit.DisplayNameTest do
  use ExUnit.Case, async: true

  alias Crit.DisplayName

  describe "normalize/1" do
    test "trims whitespace" do
      assert DisplayName.normalize("  Alice  ") == "Alice"
    end

    test "truncates to max length (40)" do
      long_name = String.duplicate("a", 50)
      result = DisplayName.normalize(long_name)
      assert String.length(result) == 40
    end

    test "returns nil for blank string" do
      assert DisplayName.normalize("") == nil
      assert DisplayName.normalize("   ") == nil
    end

    test "returns nil for non-binary input" do
      assert DisplayName.normalize(nil) == nil
      assert DisplayName.normalize(123) == nil
    end

    test "preserves valid name unchanged" do
      assert DisplayName.normalize("Alice") == "Alice"
    end

    test "handles unicode characters" do
      assert DisplayName.normalize("Ólafur") == "Ólafur"
    end

    test "trims then truncates" do
      padded = "  " <> String.duplicate("x", 50)
      result = DisplayName.normalize(padded)
      assert String.length(result) == 40
      assert result == String.duplicate("x", 40)
    end
  end

  describe "the [bot] suffix" do
    test "is reserved for service accounts, in any case and with trailing spaces" do
      for name <- ["helper[bot]", "Helper[BOT]", "x [Bot]", "helper[bot]   ", "  [bot]"] do
        assert DisplayName.parse(name) == {:error, :reserved}, name
        assert DisplayName.normalize(name) == nil, name
        assert DisplayName.reserved?(name), name
      end
    end

    test "only counts at the end of the name" do
      assert DisplayName.parse("[bot] fan") == {:ok, "[bot] fan"}
      assert DisplayName.parse("robot") == {:ok, "robot"}
      refute DisplayName.reserved?(nil)
    end

    test "is checked after truncation, so a long name can't hide it" do
      name = String.duplicate("a", 35) <> "[bot]"
      assert DisplayName.parse(name) == {:error, :reserved}
    end

    test "strip_bot_suffix/1 removes it, repeated and in any case" do
      assert DisplayName.strip_bot_suffix("octocat[bot]") == "octocat"
      assert DisplayName.strip_bot_suffix(" Octo Cat [BOT] ") == "Octo Cat"
      assert DisplayName.strip_bot_suffix("x[bot][Bot]") == "x"
      assert DisplayName.strip_bot_suffix("[bot] fan") == "[bot] fan"
      assert DisplayName.strip_bot_suffix("[bot]") == nil
      assert DisplayName.strip_bot_suffix("   ") == nil
      assert DisplayName.strip_bot_suffix(nil) == nil
    end

    test "parse/1 reports blank names" do
      assert DisplayName.parse("  ") == {:error, :blank}
      assert DisplayName.parse(nil) == {:error, :blank}
    end
  end
end
