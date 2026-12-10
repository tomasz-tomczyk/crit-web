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

  @doc "The suffix that marks a service account's name."
  def bot_suffix, do: @bot_suffix
end
