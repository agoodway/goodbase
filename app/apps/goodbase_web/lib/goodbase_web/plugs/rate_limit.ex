defmodule GoodBaseWeb.Plugs.RateLimit do
  @moduledoc """
  Plug that enforces a `GoodBase.RateLimit` bucket on HTTP requests.

      plug GoodBaseWeb.Plugs.RateLimit, bucket: :api, by: :api_key, format: :json
      plug GoodBaseWeb.Plugs.RateLimit, bucket: :exports, scale: 60_000, limit: 5, by: :account

  ## Options

    * `:bucket` - required bucket name (atom), looked up via `GoodBase.RateLimit.bucket_config/1`
      or paired with `:scale` and `:limit`.
    * `:by` - how to derive the identifier from `conn` (default `:ip`):
      `:ip`, `:api_key`, `:account`, `:user`, `{module, function}`, or a 1-arity function.
      `:api_key` counts per credential holder: each admin API key, each user
      through each OAuth client, and each service account across all its
      credentials. `:user` also counts a service account as one caller.
      Returning `nil` skips the check for that request.
    * `:format` - how to render HTTP 429 on denial (default `:auto`):
      `:auto` (JSON when the request format is `"json"`, otherwise HTML),
      `:json` (`GoodBaseWeb.ErrorJSON`), `:oauth` (OAuth JSON error body),
      `:html` (`GoodBaseWeb.ErrorHTML`), or `{module, function}` / 2-arity function
      `(conn, retry_after_ms -> Plug.Conn.t())`.
    * `:scale` / `:limit` - optional inline window (ms) and limit for ad-hoc buckets.
    * `:increment` - optional hit cost (default `1`).

  Denied responses always set the `retry-after` header in whole seconds (minimum 1)
  and halt the connection.
  """
  @behaviour Plug

  import Phoenix.Controller, only: [get_format: 1, json: 2, put_view: 2, render: 2]
  import Plug.Conn

  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.RateLimit
  alias GoodBaseWeb.ClientIP

  @impl Plug
  def init(opts) do
    bucket = Keyword.fetch!(opts, :bucket)

    unless is_atom(bucket) do
      raise ArgumentError, "RateLimit plug expects :bucket to be an atom, got: #{inspect(bucket)}"
    end

    %{
      bucket: bucket,
      by: Keyword.get(opts, :by, :ip),
      format: Keyword.get(opts, :format, :auto),
      scale: Keyword.get(opts, :scale),
      limit: Keyword.get(opts, :limit),
      increment: Keyword.get(opts, :increment, 1)
    }
  end

  @impl Plug
  def call(conn, config) do
    case identifier(conn, config.by) do
      nil ->
        conn

      id ->
        check_conn(conn, id, config)
    end
  end

  defp check_conn(conn, id, config) do
    case RateLimit.check(config.bucket, id, check_opts(conn, config)) do
      {:allow, _count} ->
        conn

      {:deny, retry_after_ms} ->
        deny(conn, retry_after_ms, config.format)
    end
  end

  defp check_opts(conn, config) do
    [
      scale: config.scale,
      limit: config.limit,
      increment: config.increment,
      account_id: account_id(conn)
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp account_id(conn) do
    case conn.assigns do
      %{current_account: %{id: id}} -> id
      %{current_scope: %{account: %{id: id}}} -> id
      _ -> nil
    end
  end

  defp identifier(conn, :ip), do: ClientIP.from_conn(conn)

  defp identifier(conn, :api_key) do
    case conn.assigns do
      %{current_scope: %{service_account: %ServiceAccount{id: id}}} ->
        "sa:#{id}"

      %{current_admin_api_key: %{id: id}} ->
        to_string(id)

      %{current_oauth_token: %{client_id: client_id}, current_user: %{id: user_id}} ->
        "oauth:#{user_id}:#{client_id || "unknown"}"

      _ ->
        ClientIP.from_conn(conn)
    end
  end

  defp identifier(conn, :account) do
    case account_id(conn) do
      nil -> ClientIP.from_conn(conn)
      id -> to_string(id)
    end
  end

  defp identifier(conn, :user) do
    case conn.assigns do
      %{current_scope: %{service_account: %ServiceAccount{id: id}}} -> "sa:#{id}"
      %{current_user: %{id: id}} -> to_string(id)
      %{current_scope: %{user: %{id: id}}} -> to_string(id)
      _ -> ClientIP.from_conn(conn)
    end
  end

  defp identifier(conn, {mod, fun}) when is_atom(mod) and is_atom(fun) do
    apply(mod, fun, [conn])
  end

  defp identifier(conn, fun) when is_function(fun, 1) do
    fun.(conn)
  end

  defp deny(conn, retry_after_ms, format) do
    seconds = RateLimit.retry_after_seconds(retry_after_ms)
    conn = put_resp_header(conn, "retry-after", Integer.to_string(seconds))

    conn
    |> render_denied(retry_after_ms, resolve_format(conn, format))
    |> halt()
  end

  defp resolve_format(conn, :auto) do
    if get_format(conn) == "json", do: :json, else: :html
  end

  defp resolve_format(_conn, format), do: format

  defp render_denied(conn, _retry_after_ms, :json) do
    conn
    |> put_status(:too_many_requests)
    |> put_view(json: GoodBaseWeb.ErrorView.for_format(:json))
    |> render("429.json")
  end

  defp render_denied(conn, _retry_after_ms, :oauth) do
    conn
    |> put_status(:too_many_requests)
    |> json(%{
      "error" => "rate_limited",
      "error_description" => "Too many requests. Please try again later."
    })
  end

  defp render_denied(conn, _retry_after_ms, :html) do
    conn
    |> put_status(:too_many_requests)
    |> put_view(html: GoodBaseWeb.ErrorView.for_format(:html))
    |> render("429.html")
  end

  defp render_denied(conn, retry_after_ms, {mod, fun}) when is_atom(mod) and is_atom(fun) do
    apply(mod, fun, [conn, retry_after_ms])
  end

  defp render_denied(conn, retry_after_ms, fun) when is_function(fun, 2) do
    fun.(conn, retry_after_ms)
  end
end
