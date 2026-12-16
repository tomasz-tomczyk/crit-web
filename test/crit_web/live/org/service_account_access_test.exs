defmodule CritWeb.Org.ServiceAccountAccessTest do
  use ExUnit.Case, async: true

  import CritWeb.Org.ServiceAccountAccess
  doctest CritWeb.Org.ServiceAccountAccess

  describe "scopes/2" do
    test "maps each reviews choice" do
      assert scopes("none", "none") == []
      assert scopes("read", "none") == ["reviews:read"]
      assert scopes("share", "none") == ["reviews:read", "reviews:write"]
      assert scopes("delete", "none") == ["reviews:read", "reviews:write", "reviews:delete"]
    end

    test "maps each comments choice" do
      assert scopes("none", "read") == ["comments:read"]
      assert scopes("none", "write") == ["comments:read", "comments:write"]
    end

    test "joins both choices" do
      assert scopes("read", "write") == ["reviews:read", "comments:read", "comments:write"]
    end

    test "an unknown or missing value counts as none" do
      assert scopes("admin", nil) == []
      assert scopes(nil, "read") == ["comments:read"]
    end

    test "every scope it returns is a valid token scope" do
      for {r, _} <- reviews_levels(), {c, _} <- comments_levels() do
        assert scopes(r, c) -- Crit.ServiceAccountToken.valid_scopes() == []
      end
    end
  end

  describe "phrases/1" do
    test "words each choice the page offers" do
      assert phrases(scopes("delete", "write")) == [
               "read, share and delete reviews",
               "read and write comments"
             ]

      assert phrases(scopes("read", "none")) == ["read reviews"]
      assert phrases(scopes("none", "read")) == ["read comments"]
      assert phrases([]) == []
    end

    test "words any mix an older token can hold" do
      assert phrases(["reviews:write"]) == ["share reviews"]
      assert phrases(["reviews:delete", "comments:write"]) == ["delete reviews", "write comments"]
      assert phrases(["reviews:write", "reviews:read"]) == ["read and share reviews"]
    end
  end

  describe "summary/1" do
    test "labels each part" do
      assert summary(scopes("delete", "write")) ==
               "Reviews: read, share and delete. Comments: read and write."

      assert summary(["comments:read"]) == "Comments: read."
      assert summary(["reviews:write"]) == "Reviews: share."
      assert summary([]) == "No access."
    end
  end

  describe "relative_day/2" do
    test "counts whole UTC days" do
      now = ~U[2026-12-16 23:00:00Z]

      assert relative_day(~U[2026-12-16 01:00:00Z], now) == "Today"
      assert relative_day(~U[2026-12-17 00:30:00Z], now) == "Tomorrow"
      assert relative_day(~U[2026-12-21 12:00:00Z], now) == "In 5 days"
      assert relative_day(~U[2026-12-15 12:00:00Z], now) == "Yesterday"
      assert relative_day(~U[2026-12-13 12:00:00Z], now) == "3 days ago"
    end
  end
end
