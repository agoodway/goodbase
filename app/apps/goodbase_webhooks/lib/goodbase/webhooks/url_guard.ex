defmodule GoodBase.Webhooks.UrlGuard do
  @moduledoc """
  Decides whether a webhook URL may be called, so an account member cannot
  point a webhook at the installation's own network.

  A URL passes when it is `https` (or `http` for a host in `allow_hosts`),
  has no userinfo, is at most 2,048 characters, and every address its host
  resolves to is public: not loopback, private, link-local, CGNAT,
  unspecified, multicast, reserved, documentation, or an IPv4-mapped or
  NAT64 form of one of those. Hosts in `config :goodbase_webhooks,
  GoodBase.Webhooks, allow_hosts: [...]` (dev and test list `localhost`)
  skip the address check.

  `check/2` returns the address it approved. The sender connects to that
  address, so a DNS answer that changes after the check cannot redirect the
  request to an internal host.
  """

  import Bitwise

  @max_length 2048

  @type reason ::
          :invalid | :scheme | :userinfo | :too_long | :unresolvable | :address_not_allowed
  @type checked :: %{uri: URI.t(), address: :inet.ip_address()}

  @doc """
  Checks `url`. Options: `:resolver`, a function from a host (string) to
  `{:ok, [address]}` or `{:error, term}` (default: A and AAAA lookups), and
  `:allow_hosts` (default: from config).
  """
  @spec check(String.t(), keyword()) :: {:ok, checked()} | {:error, reason()}
  def check(url, opts \\ [])

  def check(url, _opts) when not is_binary(url), do: {:error, :invalid}
  def check(url, _opts) when byte_size(url) > @max_length, do: {:error, :too_long}

  def check(url, opts) do
    resolver = Keyword.get(opts, :resolver, &resolve/1)
    allow_hosts = Keyword.get_lazy(opts, :allow_hosts, &allow_hosts/0)

    with {:ok, uri} <- parse(url),
         host = String.downcase(uri.host),
         allowed? = host in allow_hosts,
         :ok <- check_scheme(uri.scheme, allowed?),
         :ok <- check_userinfo(uri.userinfo),
         {:ok, addresses} <- addresses(host, resolver),
         :ok <- check_addresses(addresses, allowed?) do
      {:ok, %{uri: uri, address: pick(addresses)}}
    end
  end

  @doc "A sentence a person can act on for each refusal."
  @spec message(reason()) :: String.t()
  def message(:invalid), do: "must be a valid URL"
  def message(:scheme), do: "must start with https://"
  def message(:userinfo), do: "must not contain a user name or password"
  def message(:too_long), do: "must be at most #{@max_length} characters"
  def message(:unresolvable), do: "host could not be found"
  def message(:address_not_allowed), do: "must be a public address, not a private or local one"

  @doc "True when `address` is a public unicast address."
  @spec public?(:inet.ip_address()) :: boolean()
  def public?({a, b, c, _d} = ip) when is_integer(a) and is_integer(b) and is_integer(c),
    do: not private_v4?(ip)

  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public?(v4(hi, lo))
  def public?({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}), do: public?(v4(hi, lo))
  # Unspecified, loopback and the deprecated IPv4-compatible block.
  def public?({0, 0, 0, 0, 0, 0, _, _}), do: false

  def public?({a, b, _, _, _, _, _, _}) do
    not ((a &&& 0xFE00) == 0xFC00 or
           (a &&& 0xFFC0) == 0xFE80 or
           (a &&& 0xFF00) == 0xFF00 or
           (a == 0x2001 and b == 0x0DB8))
  end

  # Each range as {network, prefix length}: this network, private, loopback,
  # multicast and reserved (224/3), shared (100.64/10), link-local, the
  # documentation and benchmarking nets, and 192.0.0/24.
  @private_v4 [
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

  defp private_v4?(ip) do
    Enum.any?(@private_v4, fn {network, bits} ->
      v4_int(ip) >>> (32 - bits) == v4_int(network) >>> (32 - bits)
    end)
  end

  defp v4_int({a, b, c, d}), do: a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d

  defp v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}

  defp parse(url) do
    case URI.new(url) do
      {:ok, %URI{host: host} = uri} when is_binary(host) and host != "" -> {:ok, uri}
      _other -> {:error, :invalid}
    end
  end

  defp check_scheme("https", _allowed?), do: :ok
  defp check_scheme("http", true), do: :ok
  defp check_scheme(_scheme, _allowed?), do: {:error, :scheme}

  defp check_userinfo(nil), do: :ok
  defp check_userinfo(_userinfo), do: {:error, :userinfo}

  defp addresses(host, resolver) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} ->
        {:ok, [ip]}

      {:error, _} ->
        case resolver.(host) do
          {:ok, [_ | _] = ips} -> {:ok, ips}
          _other -> {:error, :unresolvable}
        end
    end
  end

  defp check_addresses(_addresses, true), do: :ok

  defp check_addresses(addresses, false) do
    if Enum.all?(addresses, &public?/1), do: :ok, else: {:error, :address_not_allowed}
  end

  # IPv4 first: more receivers listen on it.
  defp pick(addresses), do: Enum.find(addresses, &(tuple_size(&1) == 4)) || hd(addresses)

  defp resolve(host) do
    name = String.to_charlist(host)

    ips =
      for family <- [:inet, :inet6],
          {:ok, found} <- [:inet.getaddrs(name, family)],
          ip <- found,
          do: ip

    if ips == [], do: {:error, :nxdomain}, else: {:ok, Enum.uniq(ips)}
  end

  defp allow_hosts do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks, [])
    |> Keyword.get(:allow_hosts, [])
    |> Enum.map(&String.downcase/1)
  end
end
