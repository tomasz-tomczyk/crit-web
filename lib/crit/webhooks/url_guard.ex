defmodule Crit.Webhooks.URLGuard do
  @moduledoc """
  The SSRF guard for webhook URLs. Runs when a URL is saved and again before
  every delivery.

  `check/2` parses the URL, resolves the host (`Crit.Webhooks.Resolver`)
  and refuses it when **any** address is not a public unicast address. It
  returns the address to connect to, and `Crit.Webhooks.DeliverWorker`
  connects to exactly that address (with Host and TLS SNI set to the
  hostname), so a second DNS lookup can't swap in a private address (DNS
  rebinding).

  Rules:

    * `https` only on the hosted service. `http` is also allowed on
      self-hosted instances and when private hosts are allowed.
    * No user info (`user:pass@`), no non-ASCII host, no shorthand IPv4
      forms (`2130706433`, `0x7f.1`): write a name or a dotted address.
    * Refused addresses: loopback, private (RFC 1918), CGNAT, link-local,
      documentation and benchmark ranges, unspecified, multicast,
      reserved, broadcast; IPv6 loopback, ULA (`fc00::/7`), link-local,
      multicast, documentation, NAT64 (`64:ff9b::/96`), 6to4 and Teredo
      (never public, refused when their IPv4 address is); local-use NAT64
      (`64:ff9b:1::/48`) always. IPv4-mapped, IPv4-translated
      (`::ffff:0:a.b.c.d`) and IPv4-compatible IPv6 are judged by their
      IPv4 address.
    * `WEBHOOK_ALLOW_PRIVATE_HOSTS=true` (self-hosted, or a local test
      receiver) allows the private, loopback, CGNAT and link-local ranges.
      Cloud metadata addresses, unspecified, multicast and reserved
      addresses stay refused.
  """

  alias Crit.Webhooks.Resolver

  import Bitwise

  @type target :: %{uri: URI.t(), host: String.t(), ip: :inet.ip_address()}

  # Cloud metadata endpoints: AWS/GCP/Azure/OpenStack, AWS ECS task
  # metadata, AWS IPv6 IMDS, Alibaba Cloud. Refused even when private hosts
  # are allowed.
  @metadata_ips [
    {169, 254, 169, 254},
    {169, 254, 170, 2},
    {169, 254, 170, 23},
    {100, 100, 100, 200},
    {0xFD00, 0x0EC2, 0, 0, 0, 0, 0, 0x0254},
    {0xFD00, 0x0EC2, 0, 0, 0, 0, 0, 0x0023}
  ]

  # Refused always.
  @blocked_v4 [
    {{0, 0, 0, 0}, 8},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]

  # Refused unless private hosts are allowed.
  @private_v4 [
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24}
  ]

  @blocked_v6 [
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @private_v6 [
    {{0, 0, 0, 0, 0, 0, 0, 1}, 128},
    {{0x0100, 0, 0, 0, 0, 0, 0, 0}, 64},
    {{0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0}, 32},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10}
  ]

  @doc """
  Checks `url` and resolves its host. Returns `{:ok, target}` or
  `{:error, message}` (a short message fit for a form error or the
  delivery log).

  Options: `resolve: false` checks only the URL's shape and returns
  `{:ok, nil}`.
  """
  @spec check(String.t(), keyword()) :: {:ok, target() | nil} | {:error, String.t()}
  def check(url, opts \\ [])

  def check(url, opts) when is_binary(url) do
    with {:ok, uri} <- parse(url),
         {:ok, host} <- check_host(uri) do
      if Keyword.get(opts, :resolve, true) do
        resolve_target(uri, host)
      else
        {:ok, nil}
      end
    end
  end

  def check(_url, _opts), do: {:error, scheme_error()}

  @doc """
  Whether `ip` may be a webhook target. `allow_private?` defaults to the
  `WEBHOOK_ALLOW_PRIVATE_HOSTS` setting.
  """
  @spec allowed_ip?(:inet.ip_address(), boolean()) :: boolean()
  def allowed_ip?(ip, allow_private? \\ allow_private_hosts?()) do
    case classify(ip) do
      :public -> true
      :private -> allow_private?
      :blocked -> false
    end
  end

  @doc "Whether `WEBHOOK_ALLOW_PRIVATE_HOSTS=true` is set."
  def allow_private_hosts?, do: Application.get_env(:crit, :webhook_allow_private_hosts) == true

  @doc "The URL schemes webhooks may use on this instance."
  def allowed_schemes do
    if selfhosted?() or allow_private_hosts?(), do: ["https", "http"], else: ["https"]
  end

  ## URL shape

  defp parse(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(host) and host != "" ->
        cond do
          scheme not in allowed_schemes() -> {:error, scheme_error()}
          uri.userinfo != nil -> {:error, "must not contain a user name or password"}
          true -> {:ok, uri}
        end

      # URI.new/1 refuses raw non-ASCII characters.
      {:error, _} ->
        if ascii?(url),
          do: {:error, scheme_error()},
          else: {:error, "must use an ASCII (punycode) host name"}

      _ ->
        {:error, scheme_error()}
    end
  end

  defp ascii?(string), do: string =~ ~r/\A[\x00-\x7F]*\z/

  defp check_host(%URI{host: host}) do
    host = String.downcase(host)

    cond do
      not ascii_host?(host) ->
        {:error, "must use an ASCII (punycode) host name"}

      match?({:ok, _}, parse_ip(host)) ->
        {:ok, host}

      shorthand_ipv4?(host) ->
        {:error, "must use a host name or a dotted IPv4 address"}

      true ->
        {:ok, host}
    end
  end

  defp ascii_host?(host), do: host =~ ~r/\A[a-z0-9.\-_:]+\z/

  # Hosts that some resolvers read as an IPv4 address although they aren't
  # dotted quads: "2130706433", "0x7f.1", "127.1", "0177.0.0.1".
  defp shorthand_ipv4?(host),
    do: host =~ ~r/\A[0-9.]+\z/ or host =~ ~r/\A(0x[0-9a-f]*\.?)+[0-9a-fx.]*\z/

  ## Resolution

  defp resolve_target(uri, host) do
    with {:ok, ips} <- addresses(host) do
      allow_private? = allow_private_hosts?()

      if Enum.all?(ips, &allowed_ip?(&1, allow_private?)) do
        {:ok, %{uri: uri, host: host, ip: pick(ips)}}
      else
        {:error, "resolves to a private or reserved address"}
      end
    end
  end

  defp addresses(host) do
    case parse_ip(host) do
      {:ok, ip} ->
        {:ok, [ip]}

      :error ->
        case Resolver.resolve(host) do
          {:ok, [_ | _] = ips} -> {:ok, ips}
          _ -> {:error, "could not be resolved"}
        end
    end
  end

  # Prefer IPv4: many hosts have no working IPv6 route.
  defp pick(ips), do: Enum.find(ips, &(tuple_size(&1) == 4)) || hd(ips)

  defp parse_ip(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  ## Address classes

  defp classify(ip) when ip in @metadata_ips, do: :blocked

  defp classify({_, _, _, _} = ip) do
    cond do
      Enum.any?(@blocked_v4, &in_cidr?(ip, &1)) -> :blocked
      ip == {255, 255, 255, 255} -> :blocked
      Enum.any?(@private_v4, &in_cidr?(ip, &1)) -> :private
      true -> :public
    end
  end

  # IPv4-mapped (::ffff:a.b.c.d): judged by the IPv4 address.
  defp classify({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: classify(embedded_v4(hi, lo))

  # IPv4-translated (::ffff:0:a.b.c.d, SIIT): judged by the IPv4 address.
  defp classify({0, 0, 0, 0, 0xFFFF, 0, hi, lo}), do: classify(embedded_v4(hi, lo))

  defp classify({0, 0, 0, 0, 0, 0, 0, 0}), do: :blocked
  defp classify({0, 0, 0, 0, 0, 0, 0, 1}), do: :private

  # IPv4-compatible (::a.b.c.d, deprecated): judged by the IPv4 address.
  defp classify({0, 0, 0, 0, 0, 0, hi, lo}), do: classify(embedded_v4(hi, lo))

  # NAT64 (64:ff9b::/96) and 6to4 (2002::/16) reach an IPv4 address: never
  # public, and refused outright when that address is.
  defp classify({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}), do: at_least_private(embedded_v4(hi, lo))
  defp classify({0x2002, hi, lo, _, _, _, _, _}), do: at_least_private(embedded_v4(hi, lo))

  # Local-use NAT64 (64:ff9b:1::/48): where the IPv4 address sits depends
  # on the network's prefix length, so it can't be checked. Refused.
  defp classify({0x64, 0xFF9B, 1, _, _, _, _, _}), do: :blocked

  # Teredo (2001::/32) tunnels to the client's IPv4 address, stored
  # inverted in the last 32 bits.
  defp classify({0x2001, 0, _, _, _, _, hi, lo}),
    do: at_least_private(embedded_v4(bxor(hi, 0xFFFF), bxor(lo, 0xFFFF)))

  defp classify({_, _, _, _, _, _, _, _} = ip) do
    cond do
      Enum.any?(@blocked_v6, &in_cidr?(ip, &1)) -> :blocked
      Enum.any?(@private_v6, &in_cidr?(ip, &1)) -> :private
      true -> :public
    end
  end

  defp at_least_private(v4) do
    case classify(v4) do
      :blocked -> :blocked
      _ -> :private
    end
  end

  defp embedded_v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}

  defp in_cidr?(ip, {net, prefix}) when tuple_size(ip) == tuple_size(net) do
    bits = tuple_size(ip) * if(tuple_size(ip) == 4, do: 8, else: 16)
    shift = bits - prefix
    to_int(ip) >>> shift == to_int(net) >>> shift
  end

  defp in_cidr?(_ip, _cidr), do: false

  defp to_int({a, b, c, d}), do: a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d

  defp to_int({_, _, _, _, _, _, _, _} = ip),
    do: ip |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> acc <<< 16 ||| part end)

  defp scheme_error do
    if "http" in allowed_schemes(),
      do: "must be an http(s) URL",
      else: "must be an https URL"
  end

  defp selfhosted?, do: Application.get_env(:crit, :selfhosted) == true
end
