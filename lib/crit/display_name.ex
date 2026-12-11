defmodule Crit.DisplayName do
  @max_length 40
  @bot_suffix "[bot]"

  @doc """
  Parse a display name chosen by a person: trim whitespace and truncate to
  #{@max_length} characters.

  Returns `{:ok, name}`, `{:error, :blank}`, or `{:error, :reserved}` when the
  name ends in `#{@bot_suffix}` (any case). That suffix marks service accounts,
  so people can't take it.
  """
  def parse(name) when is_binary(name) do
    trimmed = name |> String.trim() |> String.slice(0, @max_length)

    cond do
      trimmed == "" -> {:error, :blank}
      reserved?(trimmed) -> {:error, :reserved}
      true -> {:ok, trimmed}
    end
  end

  def parse(_), do: {:error, :blank}

  @doc """
  Like `parse/1`, but returns the name or `nil` for a blank or reserved name.
  """
  def normalize(name) do
    case parse(name) do
      {:ok, name} -> name
      {:error, _} -> nil
    end
  end

  @doc "True if `name` ends in `#{@bot_suffix}`, ignoring case and surrounding whitespace."
  def reserved?(name) when is_binary(name) do
    name |> String.trim() |> String.downcase() |> String.ends_with?(@bot_suffix)
  end

  def reserved?(_), do: false

  @doc """
  Removes a trailing `#{@bot_suffix}` (any case, repeated) and surrounding
  whitespace from a name we did not let a person choose (an OAuth profile
  name, a share payload). Returns `nil` when nothing is left.

      iex> Crit.DisplayName.strip_bot_suffix("octocat[bot]")
      "octocat"
      iex> Crit.DisplayName.strip_bot_suffix(" [BOT] ")
      nil
  """
  def strip_bot_suffix(name) when is_binary(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" ->
        nil

      reserved?(trimmed) ->
        trimmed
        |> String.slice(0, String.length(trimmed) - String.length(@bot_suffix))
        |> strip_bot_suffix()

      true ->
        trimmed
    end
  end

  def strip_bot_suffix(name), do: name

  @doc "The suffix that marks a service account's name."
  def bot_suffix, do: @bot_suffix
end
