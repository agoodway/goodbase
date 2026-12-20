defmodule GoodBase.Oauth.MetadataDocument do
  @moduledoc """
  Fetches Client ID Metadata Documents over public HTTPS with SSRF guards.
  """

  alias GoodBase.Outbound
  alias GoodBase.Outbound.Address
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
        if Address.public?(ip), do: :ok, else: {:error, :unsafe_destination}

      {:error, :einval} ->
        :ok
    end
  end

  defp resolve_public(url, opts) do
    host = URI.parse(url).host
    resolver = Keyword.get(opts, :dns) || cimd_dns()

    case resolver.(host) do
      {:ok, ips} ->
        if ips != [] and Enum.all?(ips, &Address.public?/1) do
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
    case Enum.filter(ips, &Address.public?/1) do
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
    limit = body_limit()

    pinned =
      Outbound.request_options(uri, ip,
        headers: [{"accept", "application/json"}],
        connect_timeout: timeout,
        transport_opts: transport_opts(uri.host)
      )

    options = [
      decode_body: false,
      receive_timeout: timeout,
      into: &collect_limited_body(&1, &2, limit)
    ]

    case Req.get(pinned ++ options) do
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

  defp transport_opts(host) do
    [
      server_name_indication: String.to_charlist(host),
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get()
    ]
  end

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

  defp timeout_ms do
    Keyword.get(oauth_env(), :cimd_timeout_ms, 3_000)
  end

  defp body_limit do
    Keyword.get(oauth_env(), :cimd_body_limit, 16_384)
  end

  defp cimd_http, do: Keyword.get(oauth_env(), :cimd_http, &default_http/2)
  defp cimd_dns, do: Keyword.get(oauth_env(), :cimd_dns, &Address.resolve/1)
  defp oauth_env, do: Application.fetch_env!(:goodbase, GoodBase.Oauth)
end
