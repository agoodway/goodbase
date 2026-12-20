defmodule GoodBase.Outbound do
  @moduledoc """
  Requests to URLs that someone outside the installation supplied, such as a
  webhook endpoint or an OAuth client's metadata document.

  Resolve the URL's host and check every address with
  `GoodBase.Outbound.Address`, then build the request for one of them with
  `request_options/3`.
  """

  @connect_timeout 5_000

  @doc """
  Req options that send the request for `uri` to `ip`, an address the caller
  has already checked.

  The connection goes to `ip`, so a DNS answer that changed after the check
  cannot redirect it. The `host` header and Mint's `:hostname` keep the URL's
  own host, so the receiver, TLS SNI and certificate verification see the real
  name. Req neither retries nor follows redirects: a redirect's target has not
  been checked.

  Returns `:url`, `:headers`, `:connect_options`, `:retry` and `:redirect`.
  Add the method, body and response options to them.

  Options:

    * `:headers` - more request headers. A `host` header among them is dropped.
    * `:connect_timeout` - in milliseconds, 5,000 by default.
    * `:transport_opts` - socket and TLS options for Mint. They can turn off
      certificate checks and replace the SNI name, so only trusted code may
      choose them.
  """
  @spec request_options(URI.t(), :inet.ip_address(), keyword()) :: keyword()
  def request_options(%URI{} = uri, ip, opts \\ []) do
    [
      # A struct, because an IPv6 host must reach the socket without brackets.
      url: %{uri | host: to_string(:inet.ntoa(ip))},
      headers: [{"host", host_header(uri)} | caller_headers(opts)],
      connect_options:
        [hostname: uri.host, timeout: Keyword.get(opts, :connect_timeout, @connect_timeout)] ++
          Keyword.take(opts, [:transport_opts]),
      retry: false,
      redirect: false
    ]
  end

  defp caller_headers(opts) do
    opts
    |> Keyword.get(:headers, [])
    |> Enum.reject(fn {name, _value} -> String.downcase(to_string(name)) == "host" end)
  end

  # Req would otherwise send the IP address as the host on an IPv6 connection.
  defp host_header(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    if port in [nil, URI.default_port(scheme)], do: host, else: "#{host}:#{port}"
  end
end
