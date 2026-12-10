defmodule Crit.Webhooks.Resolver.Stub do
  @moduledoc """
  A resolver with canned answers, for tests and the Playwright suite. Never
  configure it in production.

  Answers per host are a list of lookups; each lookup is a list of IP
  strings. Each `resolve/1` uses the next lookup, and the last one repeats.
  So `["93.184.216.34"], ["169.254.169.254"]` resolves to a public address
  once (when the URL is saved) and to the metadata address from then on
  (when it is sent): DNS rebinding.

  Answers come from, in order:

    1. `put/2` (ExUnit tests; use a unique host per test),
    2. `config :crit, :webhook_dns_stub, %{"host" => lookups}`, where the
       key `"*"` answers any other host (test.exs sets it from the
       `WEBHOOK_DNS_STUB` env var for the e2e server),
    3. the system resolver, for hosts with no answer (so `localhost` still
       works in the e2e server).

  State is kept in `:persistent_term`, one key per host, because the
  callers (LiveView, Oban worker, test) are different processes.
  """

  @behaviour Crit.Webhooks.Resolver

  @doc "Sets the lookups for `host`. Each lookup is a list of IP strings."
  def put(host, lookups) when is_binary(host) and is_list(lookups) and lookups != [] do
    :persistent_term.put(key(host), lookups)
  end

  @impl true
  def resolve(host) do
    case lookups(host) do
      nil -> Crit.Webhooks.Resolver.Inet.resolve(host)
      lookups -> answer(host, lookups)
    end
  end

  defp lookups(host) do
    case :persistent_term.get(key(host), nil) do
      nil ->
        config = Application.get_env(:crit, :webhook_dns_stub, %{})
        Map.get(config, host) || Map.get(config, "*")

      lookups ->
        lookups
    end
  end

  defp answer(host, [current | rest]) do
    # Putting an equal value is a no-op, so a repeating answer costs nothing.
    :persistent_term.put(key(host), if(rest == [], do: [current], else: rest))

    case Enum.flat_map(current, &parse_ip/1) do
      [] -> {:error, :nxdomain}
      ips -> {:ok, ips}
    end
  end

  defp parse_ip(string) do
    case :inet.parse_strict_address(String.to_charlist(string)) do
      {:ok, ip} -> [ip]
      {:error, _} -> []
    end
  end

  defp key(host), do: {__MODULE__, String.downcase(host)}
end
