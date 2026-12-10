defmodule GoodBaseWeb.WebhookReceiver do
  @moduledoc """
  Public forwarding plug for `POST /webhooks/in/*path`.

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
    case plug() do
      nil ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(404, Jason.encode!(%{"errors" => %{"detail" => "Not Found"}}))
        |> halt()

      receiver ->
        conn = ensure_raw_body(conn)
        receiver.call(conn, receiver.init([]))
    end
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
