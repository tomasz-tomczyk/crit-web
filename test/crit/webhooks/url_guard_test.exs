defmodule Crit.Webhooks.URLGuardTest do
  @moduledoc """
  The SSRF guard: which URLs and addresses a webhook may target, with and
  without `WEBHOOK_ALLOW_PRIVATE_HOSTS`.
  """

  # async: false: tests toggle :selfhosted and :webhook_allow_private_hosts.
  use ExUnit.Case, async: false

  alias Crit.Webhooks.Resolver.Stub
  alias Crit.Webhooks.URLGuard

  setup do
    selfhosted = Application.get_env(:crit, :selfhosted)
    allow_private = Application.get_env(:crit, :webhook_allow_private_hosts)
    Application.put_env(:crit, :selfhosted, false)
    Application.delete_env(:crit, :webhook_allow_private_hosts)

    on_exit(fn ->
      restore(:selfhosted, selfhosted)
      restore(:webhook_allow_private_hosts, allow_private)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:crit, key)
  defp restore(key, value), do: Application.put_env(:crit, key, value)

  defp allow_private, do: Application.put_env(:crit, :webhook_allow_private_hosts, true)

  defp host, do: "h#{System.unique_integer([:positive])}.example.com"

  # A host that resolves to `ips` (one lookup, repeated).
  defp host_resolving_to(ips) do
    host = host()
    Stub.put(host, [List.wrap(ips)])
    host
  end

  defp ip!(string) do
    {:ok, ip} = :inet.parse_strict_address(String.to_charlist(string))
    ip
  end

  @blocked_always [
    {"0.0.0.0", "unspecified"},
    {"0.1.2.3", "this network (0/8)"},
    {"224.0.0.1", "multicast"},
    {"239.255.255.250", "multicast"},
    {"240.0.0.1", "reserved"},
    {"255.255.255.255", "broadcast"},
    {"169.254.169.254", "cloud metadata"},
    {"169.254.170.2", "ECS task metadata"},
    {"100.100.100.200", "Alibaba metadata"},
    {"fd00:ec2::254", "AWS IPv6 metadata"},
    {"::", "IPv6 unspecified"},
    {"ff02::1", "IPv6 multicast"},
    {"::ffff:169.254.169.254", "IPv4-mapped metadata"},
    {"::ffff:0.0.0.0", "IPv4-mapped unspecified"},
    {"64:ff9b::a9fe:a9fe", "NAT64 of the metadata address"},
    {"64:ff9b:1::808:808", "local-use NAT64, whatever it embeds"},
    {"::ffff:0:169.254.169.254", "IPv4-translated metadata"},
    {"2001:0:1:2:3:4:5601:5601", "Teredo to the metadata address"}
  ]

  @private [
    {"127.0.0.1", "loopback"},
    {"127.8.9.10", "loopback range"},
    {"10.0.0.1", "RFC 1918 10/8"},
    {"172.16.0.1", "RFC 1918 172.16/12"},
    {"172.31.255.255", "RFC 1918 172.16/12, top"},
    {"192.168.1.1", "RFC 1918 192.168/16"},
    {"100.64.0.1", "CGNAT"},
    {"100.127.255.254", "CGNAT, top"},
    {"169.254.1.1", "link-local"},
    {"192.0.0.8", "IETF protocol assignments"},
    {"192.0.2.1", "TEST-NET-1"},
    {"198.18.0.1", "benchmarking"},
    {"198.51.100.1", "TEST-NET-2"},
    {"203.0.113.1", "TEST-NET-3"},
    {"::1", "IPv6 loopback"},
    {"fc00::1", "IPv6 ULA fc00::/7"},
    {"fd12:3456::1", "IPv6 ULA fd00::/8"},
    {"fe80::1", "IPv6 link-local"},
    {"2001:db8::1", "IPv6 documentation"},
    {"100::1", "IPv6 discard"},
    {"::ffff:127.0.0.1", "IPv4-mapped loopback"},
    {"::ffff:10.1.2.3", "IPv4-mapped private"},
    {"::127.0.0.1", "IPv4-compatible loopback"},
    {"64:ff9b::808:808", "NAT64"},
    {"2002:c000:0201::1", "6to4"},
    {"::ffff:0:127.0.0.1", "IPv4-translated loopback"},
    {"2001:0:4136:e378:8000:63bf:80ff:fffe", "Teredo to loopback"},
    {"2001:0:4136:e378:8000:63bf:f7f7:f7f7", "Teredo to a public address"}
  ]

  @public ["93.184.216.34", "8.8.8.8", "172.32.0.1", "100.128.0.1", "2606:4700::1111"]

  describe "allowed_ip?/2" do
    for {ip, label} <- @blocked_always do
      test "refuses #{label} (#{ip}), even when private hosts are allowed" do
        refute URLGuard.allowed_ip?(ip!(unquote(ip)), false)
        refute URLGuard.allowed_ip?(ip!(unquote(ip)), true)
      end
    end

    for {ip, label} <- @private do
      test "refuses #{label} (#{ip}) unless private hosts are allowed" do
        refute URLGuard.allowed_ip?(ip!(unquote(ip)), false)
        assert URLGuard.allowed_ip?(ip!(unquote(ip)), true)
      end
    end

    for ip <- @public do
      test "allows the public address #{ip}" do
        assert URLGuard.allowed_ip?(ip!(unquote(ip)), false)
      end
    end
  end

  describe "check/2 URL shape" do
    test "the hosted service accepts https only" do
      host = host()
      assert {:ok, %{host: ^host}} = URLGuard.check("https://#{host}/hook")
      assert {:error, "must be an https URL"} = URLGuard.check("http://#{host}/hook")
    end

    test "self-hosted instances also accept http" do
      Application.put_env(:crit, :selfhosted, true)
      assert {:ok, _} = URLGuard.check("http://#{host()}/hook")
    end

    test "allowing private hosts also allows http" do
      allow_private()
      assert {:ok, _} = URLGuard.check("http://#{host()}/hook")
    end

    test "refuses other schemes and URLs without a host" do
      for url <- ["ftp://example.com", "file:///etc/passwd", "https://", "example.com", nil] do
        assert {:error, _} = URLGuard.check(url), "expected #{inspect(url)} to be refused"
      end
    end

    test "refuses user info in the URL" do
      assert {:error, "must not contain a user name or password"} =
               URLGuard.check("https://user:pass@#{host()}/hook")
    end

    test "refuses shorthand IPv4 forms that some resolvers expand" do
      for host <- ["2130706433", "0x7f.1", "127.1", "0177.0.0.1", "0x7f000001"] do
        assert {:error, "must use a host name or a dotted IPv4 address"} =
                 URLGuard.check("https://#{host}/hook"),
               "expected #{host} to be refused"
      end
    end

    test "refuses non-ASCII host names" do
      assert {:error, "must use an ASCII (punycode) host name"} =
               URLGuard.check("https://exämple.com/hook")
    end

    test "resolve: false checks the shape without a DNS lookup" do
      host = host()
      Stub.put(host, [[]])
      assert {:ok, nil} = URLGuard.check("https://#{host}/hook", resolve: false)
      assert {:error, "could not be resolved"} = URLGuard.check("https://#{host}/hook")
    end
  end

  describe "check/2 addresses" do
    test "returns the resolved address to connect to" do
      host = host_resolving_to("93.184.216.34")

      assert {:ok, %{host: ^host, ip: {93, 184, 216, 34}, uri: %URI{port: 443}}} =
               URLGuard.check("https://#{host}/hook")
    end

    test "refuses a host when any of its addresses is private" do
      host = host_resolving_to(["93.184.216.34", "10.0.0.5"])

      assert {:error, "resolves to a private or reserved address"} =
               URLGuard.check("https://#{host}/hook")
    end

    test "prefers an IPv4 address when a host has both" do
      host = host_resolving_to(["2606:4700::1111", "93.184.216.34"])
      assert {:ok, %{ip: {93, 184, 216, 34}}} = URLGuard.check("https://#{host}/hook")
    end

    test "refuses literal private and metadata addresses" do
      for url <- [
            "https://127.0.0.1/hook",
            "https://10.0.0.1/hook",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/hook",
            "https://[::ffff:127.0.0.1]/hook",
            "https://[fd00:ec2::254]/hook",
            "https://[fc00::1]/hook"
          ] do
        assert {:error, "resolves to a private or reserved address"} = URLGuard.check(url),
               "expected #{url} to be refused"
      end
    end

    test "a name that resolves to loopback (localhost) is refused" do
      host = host_resolving_to("127.0.0.1")
      assert {:error, _} = URLGuard.check("https://#{host}/hook")
    end

    test "a host that doesn't resolve is refused" do
      host = host()
      Stub.put(host, [[]])
      assert {:error, "could not be resolved"} = URLGuard.check("https://#{host}/hook")
    end

    test "DNS rebinding: the second lookup is checked on its own" do
      host = host()
      Stub.put(host, [["93.184.216.34"], ["169.254.169.254"]])

      assert {:ok, _} = URLGuard.check("https://#{host}/hook")

      assert {:error, "resolves to a private or reserved address"} =
               URLGuard.check("https://#{host}/hook")
    end
  end

  describe "WEBHOOK_ALLOW_PRIVATE_HOSTS" do
    test "allows loopback and private targets on any port" do
      allow_private()
      host = host_resolving_to("127.0.0.1")

      assert {:ok, %{ip: {127, 0, 0, 1}, uri: %URI{port: 4100}}} =
               URLGuard.check("http://#{host}:4100/hook")

      assert {:ok, _} = URLGuard.check("http://10.0.0.1/hook")
    end

    test "still refuses cloud metadata addresses" do
      allow_private()
      assert {:error, _} = URLGuard.check("http://169.254.169.254/latest/meta-data")
      assert {:error, _} = URLGuard.check("http://[fd00:ec2::254]/")
      assert {:error, _} = URLGuard.check("http://#{host_resolving_to("169.254.169.254")}/")
    end
  end
end
