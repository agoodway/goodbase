defmodule GoodBase.Outbound.Address do
  @moduledoc """
  Tells public IP addresses from internal ones, so a URL that someone else
  supplied cannot reach the installation's own network.

  Check every address a host resolves to, then connect to one of the checked
  addresses with `GoodBase.Outbound.request_options/3`. Connecting by name
  would look the host up again, and the second answer may differ.
  """

  import Bitwise

  # Each range as {network, prefix length}: this network, private, loopback,
  # multicast and reserved (224/3), shared (100.64/10), link-local, the
  # documentation and benchmarking nets, and 192.0.0/24.
  @internal_v4 [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{127, 0, 0, 0}, 8},
    {{224, 0, 0, 0}, 3},
    {{100, 64, 0, 0}, 10},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 168, 0, 0}, 16},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24}
  ]

  @doc """
  True when `ip` is a public unicast address.

  Loopback, private, link-local, shared, unspecified, multicast, reserved,
  documentation, benchmarking and 6to4 addresses are not public. An
  IPv4-mapped address is judged by the IPv4 address inside it.

  `:nat64` decides what happens to the NAT64 prefix `64:ff9b::/96`, whose
  addresses a gateway turns into IPv4 ones. `:refuse` (the default) refuses
  them all. `:embedded` judges the IPv4 address inside, for a network that
  reaches IPv4 hosts through NAT64.
  """
  @spec public?(:inet.ip_address(), keyword()) :: boolean()
  def public?(ip, opts \\ [])

  def public?({a, b, c, d} = ip, _opts)
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
      do: not internal_v4?(ip)

  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}, opts), do: public?(v4(hi, lo), opts)

  def public?({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}, opts),
    do: opts[:nat64] == :embedded and public?(v4(hi, lo), opts)

  # 0::/16 holds the unspecified and loopback addresses and the deprecated
  # IPv4-compatible block. 6to4 (2002::/16) embeds an IPv4 address that a
  # gateway may route to an internal host.
  def public?({a, b, _, _, _, _, _, _}, _opts) do
    not (a == 0 or
           a == 0x2002 or
           (a &&& 0xFE00) == 0xFC00 or
           (a &&& 0xFFC0) == 0xFE80 or
           (a &&& 0xFF00) == 0xFF00 or
           (a == 0x2001 and b == 0x0DB8))
  end

  def public?(_ip, _opts), do: false

  @doc """
  Looks up the A and AAAA records of `host`: IPv4 addresses first, without
  duplicates. The addresses are not checked; pass each to `public?/2`.
  """
  @spec resolve(String.t()) :: {:ok, [:inet.ip_address()]} | {:error, :nxdomain}
  def resolve(host) do
    name = String.to_charlist(host)

    ips =
      for family <- [:inet, :inet6],
          {:ok, found} <- [:inet.getaddrs(name, family)],
          ip <- found,
          do: ip

    if ips == [], do: {:error, :nxdomain}, else: {:ok, Enum.uniq(ips)}
  end

  defp internal_v4?(ip) do
    Enum.any?(@internal_v4, fn {network, bits} ->
      v4_int(ip) >>> (32 - bits) == v4_int(network) >>> (32 - bits)
    end)
  end

  defp v4_int({a, b, c, d}), do: a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d

  defp v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}
end
