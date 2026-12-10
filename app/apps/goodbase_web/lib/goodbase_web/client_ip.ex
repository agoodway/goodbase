defmodule GoodBaseWeb.ClientIP do
  @moduledoc """
  Resolves the client IP from trusted reverse-proxy headers.

  Header priority and trusted proxy CIDRs are configured under this module.
  Forwarded chains are walked from the proxy side so trusted hops are skipped.

      config :goodbase_web, GoodBaseWeb.ClientIP,
        headers: ["x-forwarded-for"],
        trusted_proxies: ["10.0.0.0/8"]

  Forwarded headers are read only when the peer is in `trusted_proxies`. Narrow
  both lists to the proxy in front of the app: a proxy that passes a
  client-supplied copy of a listed header lets a caller choose their IP.
  """

  @default_headers [
    "fly-client-ip",
    "cf-connecting-ip",
    "x-real-ip",
    "x-forwarded-for"
  ]

  @default_trusted_proxies [
    "127.0.0.0/8",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "::1/128",
    "fc00::/7"
  ]

  @doc "Resolve the client address from proxy headers, falling back to the peer address."
  @spec resolve(Plug.Conn.t()) :: :inet.ip_address()
  def resolve(conn) do
    if trusted_peer?(conn.remote_ip) do
      config(:headers, @default_headers)
      |> Enum.find_value(conn.remote_ip, &resolve_header(conn, &1))
    else
      conn.remote_ip
    end
  end

  @doc "Render an IP address tuple as a string."
  @spec to_string(:inet.ip_address()) :: String.t()
  def to_string(ip), do: ip |> :inet.ntoa() |> List.to_string()

  @doc "Resolve the client IP of `conn` and render it as a string."
  @spec from_conn(Plug.Conn.t()) :: String.t()
  def from_conn(conn), do: conn |> resolve() |> __MODULE__.to_string()

  @doc """
  Resolve the client IP of a connected LiveView socket during `mount/3`, or
  `nil` when disconnected or when peer data is unavailable.

  LiveView only exposes `x-*` headers in connect info, so headers such as
  `fly-client-ip` or `cf-connecting-ip` are not visible here.
  """
  @spec from_socket(Phoenix.LiveView.Socket.t()) :: String.t() | nil
  def from_socket(socket) do
    if Phoenix.LiveView.connected?(socket) do
      case Phoenix.LiveView.get_connect_info(socket, :peer_data) do
        %{address: address} ->
          headers = Phoenix.LiveView.get_connect_info(socket, :x_headers) || []
          from_conn(%Plug.Conn{remote_ip: address, req_headers: headers})

        _none ->
          nil
      end
    end
  end

  defp resolve_header(conn, header) do
    case Plug.Conn.get_req_header(conn, header) do
      [value | _] when value != "" -> parse_header(header, value)
      _missing -> nil
    end
  end

  defp parse_header("x-forwarded-for", value) do
    trusted = trusted_cidrs()

    value
    |> String.split(",")
    |> Enum.reverse()
    |> Enum.find_value(&untrusted_ip(&1, trusted))
  end

  defp parse_header(_header, value) do
    value
    |> String.trim()
    |> parse_ip()
    |> parsed_ip()
  end

  defp untrusted_ip(raw_ip, trusted) do
    case raw_ip |> String.trim() |> parse_ip() do
      {:ok, ip} -> if ip_in_cidrs?(ip, trusted), do: nil, else: ip
      {:error, _reason} -> nil
    end
  end

  defp parsed_ip({:ok, ip}), do: ip
  defp parsed_ip({:error, _reason}), do: nil

  defp parse_ip(value), do: value |> String.to_charlist() |> :inet.parse_address()

  defp trusted_peer?(ip), do: ip_in_cidrs?(ip, trusted_cidrs())

  defp trusted_cidrs do
    config(:trusted_proxies, @default_trusted_proxies)
    |> Enum.map(&parse_cidr/1)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_cidr(cidr) do
    with [ip_value, mask_value] <- String.split(cidr, "/"),
         {:ok, ip} <- parse_ip(ip_value),
         {mask, ""} <- Integer.parse(mask_value),
         true <- mask in 0..ip_bit_size(ip) do
      {ip, mask}
    else
      _invalid -> nil
    end
  end

  defp ip_in_cidrs?(ip, cidrs) do
    Enum.any?(cidrs, fn {network, mask} -> ip_in_cidr?(ip, network, mask) end)
  end

  defp ip_in_cidr?(ip, network, mask) when tuple_size(ip) == tuple_size(network) do
    shift = ip_bit_size(ip) - mask
    Bitwise.bsr(ip_to_integer(ip), shift) == Bitwise.bsr(ip_to_integer(network), shift)
  end

  defp ip_in_cidr?(_ip, _network, _mask), do: false

  defp ip_bit_size(ip) when tuple_size(ip) == 4, do: 32
  defp ip_bit_size(ip) when tuple_size(ip) == 8, do: 128

  defp ip_to_integer(ip) when tuple_size(ip) == 4 do
    Enum.reduce(Tuple.to_list(ip), 0, &Bitwise.bor(Bitwise.bsl(&2, 8), &1))
  end

  defp ip_to_integer(ip) when tuple_size(ip) == 8 do
    Enum.reduce(Tuple.to_list(ip), 0, &Bitwise.bor(Bitwise.bsl(&2, 16), &1))
  end

  defp config(key, default) do
    :goodbase_web
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end
end
