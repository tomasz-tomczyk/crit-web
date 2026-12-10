defmodule Crit.Webhooks.Resolver do
  @moduledoc """
  Resolves webhook hostnames for `Crit.Webhooks.URLGuard`.

  The implementation is `config :crit, :webhook_resolver, Module` (default
  `Crit.Webhooks.Resolver.Inet`, the system resolver). Tests and the
  Playwright suite use `Crit.Webhooks.Resolver.Stub`, so they can make a
  name resolve to anything, including a different address on each lookup
  (DNS rebinding).
  """

  @doc "Every A and AAAA address of `host`, or an error when there are none."
  @callback resolve(host :: String.t()) :: {:ok, [:inet.ip_address()]} | {:error, term()}

  @spec resolve(String.t()) :: {:ok, [:inet.ip_address()]} | {:error, term()}
  def resolve(host) when is_binary(host), do: impl().resolve(host)

  defp impl, do: Application.get_env(:crit, :webhook_resolver, Crit.Webhooks.Resolver.Inet)
end
