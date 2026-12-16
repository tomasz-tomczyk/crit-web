defmodule Crit.Webhooks.Resolver.Inet do
  @moduledoc "Resolves with the system resolver (`:inet.getaddrs/3`), IPv4 and IPv6."

  @behaviour Crit.Webhooks.Resolver

  @timeout 5_000

  @impl true
  def resolve(host) do
    name = String.to_charlist(host)

    addresses =
      for family <- [:inet, :inet6],
          {:ok, ips} <- [:inet.getaddrs(name, family, @timeout)],
          ip <- ips,
          uniq: true,
          do: ip

    case addresses do
      [] -> {:error, :nxdomain}
      ips -> {:ok, ips}
    end
  end
end
