defmodule GoodBaseWeb.WebhookReceiver do
  @moduledoc """
  Public forwarding plug for `GET` and `POST /webhooks/in/*path`.

  A product (or an optional app such as `goodbase_webhooks`) mounts an
  inbound webhook receiver by naming its Plug module in config:

      config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug

  The plug is looked up on each request, so `goodbase_web` never depends on
  any receiver app at compile time. When unset, every request returns 404.

  `GoodBaseWeb.Plugs.CacheBody` captures the exact raw request bytes into
  `conn.assigns.raw_body` (capped at `max_body_bytes/0`, default 256 KB) for
  requests to `POST /webhooks/in/*` whenever a receiver plug is configured.
  """
  @behaviour Plug
  alias GoodBaseWeb.Plugs.PlugCache

  import Plug.Conn

  @default_max_body_bytes 262_144

  @doc "The configured inbound webhook receiver plug, or `nil` when disabled."
  @spec plug() :: module() | nil
  def plug, do: Application.get_env(:goodbase_web, :webhook_receiver_plug)

  @doc "Maximum raw body size in bytes accepted on `POST /webhooks/in/*` (default 256 KB)."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes do
    :goodbase_web
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:max_body_bytes, @default_max_body_bytes)
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    receivers = matching_receivers(conn)
    conn = if receivers != [] and conn.method == "POST", do: ensure_raw_body(conn), else: conn
    dispatch(receivers, conn)
  end

  @doc false
  def matching_receivers(conn) do
    extra =
      for {_key, entry} <- Application.get_env(:goodbase_web, :extra_webhook_receivers, []),
          entry not in [false, nil],
          {prefix, module, opts} = normalize(entry),
          matches?(prefix, conn.path_info),
          do: {module, opts}

    # Legacy receivers only handled POST and typically consume even unknown paths.
    if conn.method == "POST" && plug(), do: extra ++ [{plug(), []}], else: extra
  end

  defp normalize({prefix, module, opts}), do: {prefix, module, opts}
  defp normalize(module) when is_atom(module), do: {:all, module, []}

  defp matches?(:all, _), do: true

  defp matches?(prefix, ["webhooks", "in" | rest] = path) when is_binary(prefix) do
    segments = String.split(prefix, "/", trim: true)

    List.starts_with?(
      if(List.starts_with?(segments, ["webhooks", "in"]), do: path, else: rest),
      segments
    )
  end

  defp dispatch([], conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{errors: %{detail: "Not Found"}}))
    |> halt()
  end

  defp dispatch([{module, opts} | rest], conn) do
    next = module.call(conn, PlugCache.fetch_init(module, opts))

    if next.halted or next.state in [:sent, :chunked, :file, :set],
      do: next,
      else: dispatch(rest, next)
  end

  # Plug.Parsers only invokes CacheBody for content types handled by its
  # configured parsers (json, urlencoded, multipart). For any other content
  # type (e.g. text/plain or XML), read the body here under the same size cap.
  defp ensure_raw_body(%{assigns: %{raw_body_too_large: true}} = conn), do: conn
  defp ensure_raw_body(%{assigns: %{raw_body: body}} = conn) when is_binary(body), do: conn

  defp ensure_raw_body(conn) do
    limit = max_body_bytes()

    case Plug.Conn.read_body(conn, length: limit + 1) do
      {:ok, body, conn} when byte_size(body) <= limit ->
        Plug.Conn.assign(conn, :raw_body, body)

      {:ok, _oversized, conn} ->
        Plug.Conn.assign(conn, :raw_body_too_large, true)

      {:more, _oversized, conn} ->
        Plug.Conn.assign(conn, :raw_body_too_large, true)

      {:error, _reason} ->
        Plug.Conn.assign(conn, :raw_body, "")
    end
  end
end
