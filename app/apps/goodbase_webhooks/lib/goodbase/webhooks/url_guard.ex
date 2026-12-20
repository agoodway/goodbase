defmodule GoodBase.Webhooks.UrlGuard do
  @moduledoc """
  Decides whether a webhook URL may be called, so an account member cannot
  point a webhook at the installation's own network.

  A URL passes when it is `https` (or `http` for a host in `allow_hosts`),
  has no userinfo, is at most 2,048 characters, and every address its host
  resolves to is public, as `GoodBase.Outbound.Address.public?/2` decides. A
  NAT64 address counts as the IPv4 address inside it. Hosts in
  `config :goodbase_webhooks, GoodBase.Webhooks, allow_hosts: [...]` (dev and
  test list `localhost`) skip the address check.

  `check/2` returns the address it approved. The sender connects to that
  address, so a DNS answer that changes after the check cannot redirect the
  request to an internal host.
  """

  alias GoodBase.Outbound.Address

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
    resolver = Keyword.get(opts, :resolver, &Address.resolve/1)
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
    if Enum.all?(addresses, &Address.public?(&1, nat64: :embedded)),
      do: :ok,
      else: {:error, :address_not_allowed}
  end

  # IPv4 first: more receivers listen on it.
  defp pick(addresses), do: Enum.find(addresses, &(tuple_size(&1) == 4)) || hd(addresses)

  defp allow_hosts do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks, [])
    |> Keyword.get(:allow_hosts, [])
    |> Enum.map(&String.downcase/1)
  end
end
