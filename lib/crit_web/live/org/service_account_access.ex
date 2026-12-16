defmodule CritWeb.Org.ServiceAccountAccess do
  @moduledoc """
  Turns token scopes into plain words for the service account page, and the
  page's two access choices (reviews, comments) into scopes.

  The token API takes a list of scopes. The page asks two questions instead
  ("Reviews: none / read / read and share / read, share and delete",
  "Comments: none / read / read and write") and maps the answers here.
  Existing tokens can hold any mix of scopes, so the words are built from
  the scopes, not from the two answers.
  """

  @reviews_levels [
    {"none", "None", []},
    {"read", "Read", ["reviews:read"]},
    {"share", "Read and share", ["reviews:read", "reviews:write"]},
    {"delete", "Read, share and delete", ["reviews:read", "reviews:write", "reviews:delete"]}
  ]

  @comments_levels [
    {"none", "None", []},
    {"read", "Read", ["comments:read"]},
    {"write", "Read and write", ["comments:read", "comments:write"]}
  ]

  # Scope -> verb, in the order the words are read.
  @review_verbs [
    {"reviews:read", "read"},
    {"reviews:write", "share"},
    {"reviews:delete", "delete"}
  ]
  @comment_verbs [{"comments:read", "read"}, {"comments:write", "write"}]

  @doc "The reviews choices as `{value, label}`."
  def reviews_levels, do: Enum.map(@reviews_levels, fn {value, label, _} -> {value, label} end)

  @doc "The comments choices as `{value, label}`."
  def comments_levels, do: Enum.map(@comments_levels, fn {value, label, _} -> {value, label} end)

  @doc """
  The scopes for a reviews choice and a comments choice. An unknown value
  counts as "none".

      iex> scopes("share", "read")
      ["reviews:read", "reviews:write", "comments:read"]
  """
  def scopes(reviews, comments) do
    level_scopes(@reviews_levels, reviews) ++ level_scopes(@comments_levels, comments)
  end

  defp level_scopes(levels, value) do
    case List.keyfind(levels, value, 0) do
      {_, _, scopes} -> scopes
      nil -> []
    end
  end

  @doc """
  What the scopes allow, as phrases: one for reviews, one for comments,
  leaving out a part with no scopes.

      iex> phrases(["reviews:read", "reviews:write", "comments:read"])
      ["read and share reviews", "read comments"]
  """
  def phrases(scopes) do
    [
      phrase(verbs(scopes, @review_verbs), "reviews"),
      phrase(verbs(scopes, @comment_verbs), "comments")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp phrase([], _noun), do: nil
  defp phrase(verbs, noun), do: join(verbs) <> " " <> noun

  @doc """
  A sentence for one token, e.g. "Reviews: read and share. Comments: read."
  """
  def summary(scopes) do
    parts =
      [
        {"Reviews", verbs(scopes, @review_verbs)},
        {"Comments", verbs(scopes, @comment_verbs)}
      ]
      |> Enum.reject(fn {_, verbs} -> verbs == [] end)
      |> Enum.map(fn {label, verbs} -> "#{label}: #{join(verbs)}." end)

    case parts do
      [] -> "No access."
      parts -> Enum.join(parts, " ")
    end
  end

  defp verbs(scopes, table) do
    for {scope, verb} <- table, scope in scopes, do: verb
  end

  @doc """
  Joins words the way people write lists: "a", "a and b", "a, b and c".
  """
  def join([one]), do: one
  def join(words), do: Enum.join(Enum.drop(words, -1), ", ") <> " and " <> List.last(words)

  @doc """
  How far `datetime` is from `now`, in whole days: "Today", "Tomorrow",
  "In 5 days", "Yesterday", "5 days ago".
  """
  def relative_day(%DateTime{} = datetime, %DateTime{} = now) do
    case Date.diff(DateTime.to_date(datetime), DateTime.to_date(now)) do
      0 -> "Today"
      1 -> "Tomorrow"
      -1 -> "Yesterday"
      n when n > 1 -> "In #{n} days"
      n -> "#{-n} days ago"
    end
  end
end
