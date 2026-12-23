defmodule GoodBase.Payments.Stripe.Client do
  @moduledoc """
  Thin `Req` client for Stripe's `/v1/*` and `/v2/*` HTTP APIs.

  - `/v1/*` requests encode POST bodies as `application/x-www-form-urlencoded`
    using Stripe's bracket notation and accept `Idempotency-Key` on `POST`.
  - `/v2/*` requests encode POST/DELETE bodies as `application/json`, require
    the pinned `Stripe-Version` header, accept `Idempotency-Key` on `POST` and
    `DELETE`, and paginate via `next_page_url`.
  - Every request rejects paths outside `/v1/` or `/v2/`, forwards optional
    `Stripe-Context`, and emits `[:goodbase_payments, :stripe, :request, *]`
    telemetry spans without secrets or raw request payloads.
  """

  @default_base_url "https://api.stripe.com"
  @default_api_version "2026-12-16.endive"
  @lookup_keys_batch_size 10
  @price_page_limit 100

  @type method :: :get | :post | :delete
  @type api_error :: %{
          status: pos_integer() | nil,
          transient?: boolean(),
          type: String.t() | nil,
          code: String.t() | nil,
          message: String.t() | nil,
          body: term()
        }

  @doc "Returns the Stripe client configuration keyword list."
  @spec config() :: keyword()
  def config, do: Application.get_env(:goodbase_payments, __MODULE__, [])

  @doc "Returns the pinned `Stripe-Version` string."
  @spec api_version(keyword()) :: String.t()
  def api_version(opts \\ []) do
    Keyword.get(opts, :api_version) ||
      Keyword.get(config(), :api_version) ||
      @default_api_version
  end

  @doc "Returns whether the configured Stripe secret key is a live-mode key."
  @spec livemode?(keyword()) :: boolean()
  def livemode?(opts \\ []) do
    case secret_key(opts) do
      {:ok, "rk_live_" <> _} -> true
      {:ok, "sk_live_" <> _} -> true
      _ -> false
    end
  end

  @doc "Returns `true` when `path` is a safe relative Stripe `/v1/` or `/v2/` API path."
  @spec valid_api_path?(term()) :: boolean()
  def valid_api_path?(path) when is_binary(path) do
    uri = URI.parse(path)

    is_nil(uri.scheme) and is_nil(uri.host) and is_binary(uri.path) and
      (String.starts_with?(uri.path, "/v1/") or String.starts_with?(uri.path, "/v2/")) and
      not String.contains?(uri.path, "..")
  end

  def valid_api_path?(_), do: false

  @doc "Sends a GET request to a Stripe `/v1/` or `/v2/` path."
  @spec get(String.t(), keyword()) :: {:ok, map()} | {:error, api_error() | atom()}
  def get(path, opts \\ []), do: request(:get, path, opts)

  @doc "Sends a POST request to a Stripe `/v1/` or `/v2/` path."
  @spec post(String.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, api_error() | atom()}
  def post(path, params \\ %{}, opts \\ []) do
    request(:post, path, Keyword.put(opts, :params, params))
  end

  @doc "Sends a DELETE request to a Stripe `/v1/` or `/v2/` path."
  @spec delete(String.t(), keyword()) :: {:ok, map()} | {:error, api_error() | atom()}
  def delete(path, opts \\ []), do: request(:delete, path, opts)

  @doc """
  Executes a Stripe API request against a relative `/v1/` or `/v2/` path.

  Supported options:
  - `:params` — query parameters for `:get`, form body for `/v1/*` `:post`, or JSON body for `/v2/*` `:post`/`:delete`
  - `:query` — explicit query parameters appended to the URL (even on `:post` or `:delete`)
  - `:idempotency_key` — `Idempotency-Key` header (`:post` on `/v1/*`, `:post`/`:delete` on `/v2/*`)
  - `:context` — `Stripe-Context` header value when non-empty
  - `:secret_key`, `:api_version`, `:base_url`, `:req_options` — per-call overrides
  """
  @spec request(method(), String.t(), keyword()) ::
          {:ok, map()} | {:error, api_error() | atom()}
  def request(method, path, opts \\ []) when method in [:get, :post, :delete] and is_list(opts) do
    with :ok <- validate_path(path),
         {:ok, api} <- api_namespace(path),
         :ok <- validate_idempotency_key(api, method, Keyword.get(opts, :idempotency_key)),
         {:ok, key} <- secret_key(opts) do
      do_request(method, api, path, key, opts)
    end
  end

  @doc """
  Fetches active Stripe prices for `lookup_keys` with `currency_options`
  expanded, batching requests by Stripe's 10-key `lookup_keys` limit.
  """
  @spec fetch_prices_by_lookup_keys([String.t()], keyword()) ::
          {:ok, [map()]} | {:error, api_error() | atom()}
  def fetch_prices_by_lookup_keys(lookup_keys, opts \\ [])
  def fetch_prices_by_lookup_keys([], _opts), do: {:ok, []}

  def fetch_prices_by_lookup_keys(lookup_keys, opts) when is_list(lookup_keys) do
    lookup_keys
    |> Enum.uniq()
    |> Enum.chunk_every(@lookup_keys_batch_size)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      params = [
        active: true,
        limit: @price_page_limit,
        lookup_keys: batch,
        expand: ["data.currency_options"]
      ]

      case get("/v1/prices", Keyword.put(opts, :params, params)) do
        {:ok, %{"data" => data}} when is_list(data) ->
          {:cont, {:ok, acc ++ data}}

        {:ok, _other} ->
          {:cont, {:ok, acc}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  Lists a single page of Stripe v2 Core Events.

  Accepts either `next_page_url: "/v2/core/events?page=..."` or query filters
  such as `created_gte: ~U[...]`, `types: [...]`, `limit: 100`.
  """
  @spec list_v2_events(keyword() | map(), keyword()) ::
          {:ok, map()} | {:error, api_error() | atom()}
  def list_v2_events(params \\ [], opts \\ []) do
    params_map = Enum.into(params, %{})

    case Map.get(params_map, :next_page_url) || Map.get(params_map, "next_page_url") do
      next_url when is_binary(next_url) and next_url != "" ->
        get(next_url, opts)

      _ ->
        query = build_v2_events_query(params_map)
        get("/v2/core/events", Keyword.put(opts, :params, query))
    end
  end

  @doc """
  Encodes a map or keyword list into Stripe's bracketed `application/x-www-form-urlencoded`
  query/body string.
  """
  @spec encode_form(map() | keyword()) :: String.t()
  def encode_form(params) do
    params
    |> flatten_params(nil)
    |> Enum.map_join("&", fn {k, v} ->
      URI.encode_www_form(k) <> "=" <> URI.encode_www_form(v)
    end)
  end

  defp do_request(method, api, path, key, opts) do
    base_url =
      Keyword.get(opts, :base_url) || Keyword.get(config(), :base_url) || @default_base_url

    version = api_version(opts)
    params = Keyword.get(opts, :params)
    extra_query = Keyword.get(opts, :query)

    {url, body_opts, extra_headers} =
      build_wire_request(base_url, method, api, path, params, extra_query)

    headers =
      [
        {"authorization", "Bearer " <> key},
        {"stripe-version", version}
      ]
      |> maybe_put_header("idempotency-key", Keyword.get(opts, :idempotency_key))
      |> maybe_put_header("stripe-context", Keyword.get(opts, :context))
      |> Kernel.++(extra_headers)

    req_options =
      Keyword.get(config(), :req_options, [])
      |> Keyword.merge(Keyword.get(opts, :req_options, []))
      |> Keyword.merge(method: method, url: url, headers: headers)
      |> Keyword.merge(body_opts)

    telemetry_meta = %{
      method: method,
      api: api,
      path: sanitize_path(path)
    }

    :telemetry.span([:goodbase_payments, :stripe, :request], telemetry_meta, fn ->
      result = execute_req(req_options)

      stop_meta =
        case result do
          {:ok, _} ->
            Map.merge(telemetry_meta, %{status: 200, result: :ok})

          {:error, %{status: status}} ->
            Map.merge(telemetry_meta, %{status: status, result: :error})
        end

      {result, stop_meta}
    end)
  end

  defp execute_req(req_options) do
    case Req.request(req_options) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, normalize_body(body)}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, build_api_error(status, normalize_body(body))}

      {:error, exception} ->
        {:error,
         %{
           status: nil,
           transient?: true,
           type: "transport_error",
           code: nil,
           message: Exception.message(exception),
           body: exception
         }}
    end
  end

  defp build_wire_request(base_url, :get, _api, path, params, extra_query) do
    merged_query = merge_query_strings(encode_if_present(params), encode_if_present(extra_query))
    {append_query(base_url <> path, merged_query), [], []}
  end

  defp build_wire_request(base_url, :post, :v1, path, params, extra_query) do
    url = append_query(base_url <> path, encode_if_present(extra_query))
    body = encode_if_present(params) || ""
    {url, [body: body], [{"content-type", "application/x-www-form-urlencoded"}]}
  end

  defp build_wire_request(base_url, :delete, :v1, path, params, extra_query) do
    merged_query = merge_query_strings(encode_if_present(params), encode_if_present(extra_query))
    {append_query(base_url <> path, merged_query), [], []}
  end

  defp build_wire_request(base_url, method, :v2, path, params, extra_query)
       when method in [:post, :delete] do
    url = append_query(base_url <> path, encode_if_present(extra_query))

    if is_nil(params) or params == %{} or params == [] do
      {url, [], []}
    else
      json_body = normalize_json_params(params)
      {url, [json: json_body], []}
    end
  end

  defp build_v2_events_query(params_map) do
    []
    |> maybe_put_param(
      "created[gte]",
      format_timestamp(params_map[:created_gte] || params_map["created_gte"])
    )
    |> maybe_put_param(
      "created[gt]",
      format_timestamp(params_map[:created_gt] || params_map["created_gt"])
    )
    |> maybe_put_param(
      "created[lte]",
      format_timestamp(params_map[:created_lte] || params_map["created_lte"])
    )
    |> maybe_put_param("limit", params_map[:limit] || params_map["limit"])
    |> maybe_put_param("types", params_map[:types] || params_map["types"])
    |> maybe_put_param("object_id", params_map[:object_id] || params_map["object_id"])
  end

  defp maybe_put_param(list, _key, nil), do: list
  defp maybe_put_param(list, _key, []), do: list
  defp maybe_put_param(list, key, value), do: list ++ [{key, value}]

  defp format_timestamp(nil), do: nil
  defp format_timestamp(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_timestamp(value) when is_binary(value), do: value

  defp validate_path(path) do
    if valid_api_path?(path), do: :ok, else: {:error, :invalid_path}
  end

  defp api_namespace(path) do
    case URI.parse(path).path do
      "/v1/" <> _ -> {:ok, :v1}
      "/v2/" <> _ -> {:ok, :v2}
      _ -> {:error, :invalid_path}
    end
  end

  defp validate_idempotency_key(_api, _method, nil), do: :ok

  defp validate_idempotency_key(:v1, :post, key) when is_binary(key) and key != "", do: :ok

  defp validate_idempotency_key(:v2, method, key)
       when method in [:post, :delete] and is_binary(key) and key != "",
       do: :ok

  defp validate_idempotency_key(api, method, key) do
    raise ArgumentError,
          "Idempotency-Key #{inspect(key)} is not supported for #{api} #{method} requests"
  end

  defp secret_key(opts) do
    key = Keyword.get(opts, :secret_key) || Keyword.get(config(), :secret_key)

    if is_binary(key) and String.trim(key) != "" do
      {:ok, String.trim(key)}
    else
      {:error, :missing_secret_key}
    end
  end

  defp maybe_put_header(headers, _name, nil), do: headers
  defp maybe_put_header(headers, _name, ""), do: headers

  defp maybe_put_header(headers, name, value) when is_binary(value),
    do: headers ++ [{name, value}]

  defp encode_if_present(nil), do: nil
  defp encode_if_present([]), do: nil
  defp encode_if_present(map) when map == %{}, do: nil
  defp encode_if_present(params), do: encode_form(params)

  defp merge_query_strings(nil, nil), do: nil
  defp merge_query_strings(a, nil), do: a
  defp merge_query_strings(nil, b), do: b
  defp merge_query_strings(a, b), do: a <> "&" <> b

  defp append_query(url, nil), do: url
  defp append_query(url, ""), do: url

  defp append_query(url, query) do
    sep = if String.contains?(url, "?"), do: "&", else: "?"
    url <> sep <> query
  end

  defp flatten_params(params, prefix) when is_map(params) do
    params
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.flat_map(fn {k, v} -> flatten_pair(prefix, to_string(k), v) end)
  end

  defp flatten_params(params, prefix) when is_list(params) do
    if pair_list?(params) do
      Enum.flat_map(params, fn {k, v} -> flatten_pair(prefix, to_string(k), v) end)
    else
      flatten_list(prefix, params)
    end
  end

  defp pair_list?([]), do: false

  defp pair_list?(list) when is_list(list) do
    Enum.all?(list, fn
      {k, _v} when is_atom(k) or is_binary(k) -> true
      _ -> false
    end)
  end

  defp flatten_pair(_prefix, _key, nil), do: []

  defp flatten_pair(nil, key, value) when is_map(value), do: flatten_params(value, key)

  defp flatten_pair(nil, key, value) when is_list(value) do
    if Keyword.keyword?(value) and value != [] do
      flatten_params(value, key)
    else
      flatten_list(key, value)
    end
  end

  defp flatten_pair(nil, key, value), do: [{key, encode_scalar(value)}]

  defp flatten_pair(prefix, key, value) when is_map(value),
    do: flatten_params(value, "#{prefix}[#{key}]")

  defp flatten_pair(prefix, key, value) when is_list(value) do
    full_key = "#{prefix}[#{key}]"

    if Keyword.keyword?(value) and value != [] do
      flatten_params(value, full_key)
    else
      flatten_list(full_key, value)
    end
  end

  defp flatten_pair(prefix, key, value), do: [{"#{prefix}[#{key}]", encode_scalar(value)}]

  defp flatten_list(prefix, items) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, idx} ->
      cond do
        is_map(item) ->
          flatten_params(item, "#{prefix}[#{idx}]")

        is_list(item) and Keyword.keyword?(item) and item != [] ->
          flatten_params(item, "#{prefix}[#{idx}]")

        is_nil(item) ->
          []

        true ->
          [{"#{prefix}[]", encode_scalar(item)}]
      end
    end)
  end

  defp encode_scalar(true), do: "true"
  defp encode_scalar(false), do: "false"
  defp encode_scalar(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp encode_scalar(value) when is_atom(value), do: Atom.to_string(value)
  defp encode_scalar(value) when is_integer(value), do: Integer.to_string(value)
  defp encode_scalar(value) when is_float(value), do: Float.to_string(value)
  defp encode_scalar(value) when is_binary(value), do: value

  defp normalize_json_params(params) when is_map(params) do
    Map.new(params, fn {k, v} -> {to_string(k), normalize_json_params(v)} end)
  end

  defp normalize_json_params(params) when is_list(params) do
    if Keyword.keyword?(params) and params != [] do
      Map.new(params, fn {k, v} -> {to_string(k), normalize_json_params(v)} end)
    else
      Enum.map(params, &normalize_json_params/1)
    end
  end

  defp normalize_json_params(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp normalize_json_params(other), do: other

  defp normalize_body(body) when is_map(body), do: body

  defp normalize_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{"raw" => body}
    end
  end

  defp normalize_body(other), do: %{"raw" => other}

  defp build_api_error(status, body) do
    err = Map.get(body, "error", %{})

    %{
      status: status,
      transient?: status == 429 or status >= 500,
      type: if(is_map(err), do: err["type"]),
      code: if(is_map(err), do: err["code"]),
      message: if(is_map(err), do: err["message"]),
      body: body
    }
  end

  defp sanitize_path(path) do
    path
    |> URI.parse()
    |> Map.get(:path, "")
  end
end
