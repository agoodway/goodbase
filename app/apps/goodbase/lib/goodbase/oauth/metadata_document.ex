defmodule GoodBase.Oauth.MetadataDocument do
  @moduledoc """
  Fetches Client ID Metadata Documents over public HTTPS with SSRF guards.
  """

  alias Plug.Conn.Utils

  @type fetch_error ::
          :invalid_url
          | :unsafe_destination
          | :redirect_forbidden
          | :invalid_content_type
          | :oversized_body
          | :invalid_document
          | :fetch_failed

  @doc "Fetch and validate a metadata document whose URL is the client_id."
  @spec fetch(String.t(), keyword()) :: {:ok, map()} | {:error, fetch_error()}
  def fetch(url, opts \\ []) when is_binary(url) do
    with :ok <- validate_url(url),
         {:ok, ips} <- resolve_public(url, opts),
         {:ok, response} <- http_get(url, ips, opts),
         :ok <- validate_response(response),
         {:ok, document} <- decode_document(response, url) do
      {:ok, document}
    end
  end

  defp validate_url(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, fragment: nil, userinfo: nil} = uri
      when is_binary(host) and host != "" ->
        validate_host(uri)

      _ ->
        {:error, :invalid_url}
    end
  end

  defp validate_host(%URI{host: host}) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} ->
        if public_ip?(ip), do: :ok, else: {:error, :unsafe_destination}

      {:error, :einval} ->
        :ok
    end
  end

  @doc "Rewrite `url` so TLS/TCP connect to `ip` while keeping the original host for SNI."
  @spec pinned_url(String.t(), :inet.ip_address()) :: String.t()
  def pinned_url(url, ip) do
    url |> URI.parse() |> Map.put(:host, ip_host(ip)) |> URI.to_string()
  end

  defp resolve_public(url, opts) do
    host = URI.parse(url).host
    resolver = Keyword.get(opts, :dns) || cimd_dns()

    case resolver.(host) do
      {:ok, ips} ->
        if ips != [] and Enum.all?(ips, &public_ip?/1) do
          {:ok, ips}
        else
          {:error, :unsafe_destination}
        end

      {:error, _} ->
        {:error, :unsafe_destination}
    end
  end

  defp http_get(url, ips, opts) do
    http = Keyword.get(opts, :http) || cimd_http()
    http.(url, ips)
  end

  defp default_http(url, ips) do
    case Enum.filter(ips, &public_ip?/1) do
      [] -> {:error, :unsafe_destination}
      public_ips -> fetch_pinned(url, public_ips)
    end
  end

  defp fetch_pinned(url, ips) do
    uri = URI.parse(url)
    timeout = timeout_ms()
    Enum.reduce_while(ips, {:error, :fetch_failed}, &pinned_attempt(&1, &2, uri, timeout))
  end

  defp pinned_attempt(ip, _acc, uri, timeout) do
    case request_pinned(uri, ip, timeout) do
      {:ok, %{status: status}} when status in 300..399 -> {:halt, {:error, :redirect_forbidden}}
      {:ok, %{status: 200} = response} -> {:halt, {:ok, Map.put(response, :resolved_ips, [ip])}}
      {:ok, _} -> {:cont, {:error, :fetch_failed}}
      {:error, :redirect_forbidden} -> {:halt, {:error, :redirect_forbidden}}
      {:error, _} -> {:cont, {:error, :fetch_failed}}
    end
  end

  defp request_pinned(uri, ip, timeout) do
    host = uri.host
    limit = body_limit()

    case Req.get(pinned_url(URI.to_string(uri), ip),
           max_redirects: 0,
           retry: false,
           redirect: false,
           decode_body: false,
           receive_timeout: timeout,
           connect_options: pinned_connect_opts(host, ip, timeout),
           headers: [{"accept", "application/json"}, {"host", host_header(uri)}],
           into: &collect_limited_body(&1, &2, limit)
         ) do
      {:ok, %{status: status}} when status in 300..399 -> {:error, :redirect_forbidden}
      {:ok, %{private: %{cimd_oversized: true}}} -> {:error, :oversized_body}
      {:ok, %{body: body} = response} -> keep_unless_oversized(response, body)
      {:error, _} -> {:error, :fetch_failed}
    end
  end

  defp collect_limited_body({:data, chunk}, {req, resp}, limit) do
    body = IO.iodata_to_binary([resp.body || "", chunk])
    limited_body_continue(req, resp, body, limit)
  end

  defp collect_limited_body(_other, acc, _limit), do: {:cont, acc}

  defp limited_body_continue(req, resp, body, limit) do
    if byte_size(body) > limit do
      private = Map.put(resp.private || %{}, :cimd_oversized, true)
      {:halt, {req, %{resp | body: body, private: private}}}
    else
      {:cont, {req, %{resp | body: body}}}
    end
  end

  defp keep_unless_oversized(response, body) do
    if oversized?(body), do: {:error, :oversized_body}, else: {:ok, response}
  end

  defp pinned_connect_opts(host, ip, timeout) do
    [
      timeout: timeout,
      hostname: host,
      transport_opts: [
        server_name_indication: String.to_charlist(host),
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get()
      ]
    ]
    |> maybe_inet6(ip)
  end

  defp maybe_inet6(opts, {_, _, _, _, _, _, _, _}), do: Keyword.put(opts, :inet6, true)
  defp maybe_inet6(opts, _), do: opts

  defp ip_host({_, _, _, _} = ip), do: ip |> :inet.ntoa() |> to_string()

  defp ip_host({_, _, _, _, _, _, _, _} = ip) do
    "[" <> (ip |> :inet.ntoa() |> to_string()) <> "]"
  end

  defp host_header(%URI{host: host, port: port, scheme: scheme}) do
    if port in [nil, default_port(scheme)], do: host, else: "#{host}:#{port}"
  end

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80
  defp default_port(_), do: nil

  defp validate_response(%{headers: headers, body: body}) do
    cond do
      not json_content_type?(headers) -> {:error, :invalid_content_type}
      oversized?(body) -> {:error, :oversized_body}
      true -> :ok
    end
  end

  defp decode_document(%{body: body}, url) do
    with {:ok, document} <- decode_json(body),
         true <- is_map(document),
         true <- document["client_id"] == url,
         uris when is_list(uris) <- document["redirect_uris"] do
      {:ok, document}
    else
      _ -> {:error, :invalid_document}
    end
  end

  defp decode_json(body) when is_binary(body), do: Jason.decode(body)
  defp decode_json(body) when is_map(body), do: {:ok, body}
  defp decode_json(_), do: :error

  defp json_content_type?(headers) do
    headers
    |> header_values("content-type")
    |> Enum.any?(&json_media_type?/1)
  end

  defp json_media_type?(value) do
    case Utils.content_type(value) do
      {:ok, "application", "json", _} -> true
      {:ok, "application", subtype, _} -> String.ends_with?(subtype, "+json")
      _ -> false
    end
  end

  defp header_values(headers, name) when is_map(headers) do
    headers
    |> Map.get(name, [])
    |> List.wrap()
    |> Enum.map(&header_value/1)
  end

  defp header_values(headers, name) when is_list(headers) do
    Enum.flat_map(headers, fn
      {key, value} ->
        if String.downcase(to_string(key)) == name, do: List.wrap(value), else: []

      _ ->
        []
    end)
  end

  defp header_value(value) when is_binary(value), do: String.downcase(value)
  defp header_value([value | _]) when is_binary(value), do: String.downcase(value)
  defp header_value(_), do: ""

  defp oversized?(body) when is_binary(body), do: byte_size(body) > body_limit()

  defp oversized?(body) when is_map(body) do
    case Jason.encode(body) do
      {:ok, json} -> byte_size(json) > body_limit()
      {:error, _} -> true
    end
  end

  defp oversized?(_), do: true

  defp resolve_host(host) do
    char = String.to_charlist(host)

    case :inet.getaddrs(char, :inet) do
      {:ok, ipv4} -> merge_ipv6(char, ipv4)
      {:error, reason} -> ipv6_only(char, reason)
    end
  end

  defp merge_ipv6(host, ipv4) do
    case :inet.getaddrs(host, :inet6) do
      {:ok, ipv6} -> {:ok, ipv4 ++ ipv6}
      {:error, _} -> {:ok, ipv4}
    end
  end

  defp ipv6_only(host, reason) do
    case :inet.getaddrs(host, :inet6) do
      {:ok, ipv6} -> {:ok, ipv6}
      {:error, _} -> {:error, reason}
    end
  end

  defp public_ip?({a, b, c, d})
       when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 do
    not private_ipv4?({a, b, c, d})
  end

  defp public_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: false
  defp public_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public_ip?(ipv4_mapped(hi, lo))
  defp public_ip?({_, _, _, _, _, _, _, _} = ip), do: public_ipv6?(ip)
  defp public_ip?(_), do: false

  defp public_ipv6?({a, _, _, _, _, _, _, _}) when a >= 0xFC00 and a <= 0xFDFF, do: false
  defp public_ipv6?({a, _, _, _, _, _, _, _}) when a >= 0xFE80 and a <= 0xFEBF, do: false
  defp public_ipv6?({a, _, _, _, _, _, _, _}) when a >= 0xFF00, do: false
  defp public_ipv6?({0, _, _, _, _, _, _, _}), do: false
  # NAT64 (64:ff9b::/96) and 6to4 (2002::/16) embed an IPv4 address that a
  # gateway may route to an internal host.
  defp public_ipv6?({0x64, 0xFF9B, 0, 0, 0, 0, _, _}), do: false
  defp public_ipv6?({0x2002, _, _, _, _, _, _, _}), do: false
  defp public_ipv6?(_), do: true

  defp ipv4_mapped(hi, lo) do
    {Bitwise.bsr(hi, 8), Bitwise.band(hi, 0xFF), Bitwise.bsr(lo, 8), Bitwise.band(lo, 0xFF)}
  end

  defp private_ipv4?({0, _, _, _}), do: true
  defp private_ipv4?({10, _, _, _}), do: true
  defp private_ipv4?({127, _, _, _}), do: true
  defp private_ipv4?({a, _, _, _}) when a >= 224, do: true
  defp private_ipv4?({169, 254, _, _}), do: true
  defp private_ipv4?({172, b, _, _}) when b in 16..31, do: true
  defp private_ipv4?({192, 168, _, _}), do: true
  defp private_ipv4?({100, b, _, _}) when b in 64..127, do: true
  defp private_ipv4?({198, b, _, _}) when b in 18..19, do: true
  defp private_ipv4?({192, 0, 0, _}), do: true
  defp private_ipv4?(_), do: false

  defp timeout_ms do
    Keyword.get(oauth_env(), :cimd_timeout_ms, 3_000)
  end

  defp body_limit do
    Keyword.get(oauth_env(), :cimd_body_limit, 16_384)
  end

  defp cimd_http, do: Keyword.get(oauth_env(), :cimd_http, &default_http/2)
  defp cimd_dns, do: Keyword.get(oauth_env(), :cimd_dns, &resolve_host/1)
  defp oauth_env, do: Application.fetch_env!(:goodbase, GoodBase.Oauth)
end
