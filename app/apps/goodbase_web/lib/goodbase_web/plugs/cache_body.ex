defmodule GoodBaseWeb.Plugs.CacheBody do
  @moduledoc """
  `Plug.Parsers` body reader that caps and keeps the raw body of:

    * `POST /oauth/register` — limited to `dcr_body_limit` bytes for
      `GoodBase.Oauth.Registration`.
    * `POST /webhooks/in/*` (when `GoodBaseWeb.WebhookReceiver.plug/0` is set)
      — limited to `GoodBaseWeb.WebhookReceiver.max_body_bytes/0` bytes. The
      exact wire bytes are stored in `conn.assigns.raw_body`, and bodies over
      the limit set `conn.assigns.raw_body_too_large` to `true` without
      retaining them. Returning a harmless empty/object stub to `Plug.Parsers`
      lets the webhook receiver plug rate-limit and verify signatures before
      decoding JSON.

  Every other request is read unchanged.
  """

  alias GoodBaseWeb.WebhookReceiver

  @doc "Reads the request body. See the module documentation."
  @spec read_body(Plug.Conn.t(), keyword()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(%Plug.Conn{method: "POST", path_info: ["oauth", "register"]} = conn, opts) do
    limit = dcr_body_limit()

    # One byte over the limit is enough to tell an oversized body apart.
    case Plug.Conn.read_body(conn, Keyword.put(opts, :length, limit + 1)) do
      {:ok, body, conn} -> {:ok, body, Plug.Conn.assign(conn, :raw_body, body)}
      {:more, body, conn} -> {:ok, "{}", Plug.Conn.assign(conn, :raw_body, body)}
      {:error, _reason} = error -> error
    end
  end

  def read_body(%Plug.Conn{method: "POST", path_info: ["webhooks", "in", _ | _]} = conn, opts) do
    if WebhookReceiver.matching_receivers(conn) != [] do
      read_webhook_body(conn, opts)
    else
      Plug.Conn.read_body(conn, opts)
    end
  end

  def read_body(conn, opts) do
    matchers = Application.get_env(:goodbase_web, :cache_body_paths, [])

    if Enum.any?(matchers, &matches?(&1, conn)) do
      case Plug.Conn.read_body(conn, opts) do
        {:ok, body, conn} -> {:ok, body, Plug.Conn.assign(conn, :raw_body, body)}
        other -> other
      end
    else
      Plug.Conn.read_body(conn, opts)
    end
  end

  defp matches?({:prefix, prefix}, conn),
    do: List.starts_with?(conn.path_info, String.split(prefix, "/", trim: true))

  defp matches?({method, path}, conn),
    do: conn.method == String.upcase(to_string(method)) and matches?(path, conn)

  defp matches?(path, conn), do: conn.request_path == path

  defp read_webhook_body(conn, opts) do
    limit = WebhookReceiver.max_body_bytes()

    case Plug.Conn.read_body(conn, Keyword.put(opts, :length, limit + 1)) do
      {:ok, body, conn} when byte_size(body) <= limit ->
        {:ok, stub_body(conn), Plug.Conn.assign(conn, :raw_body, body)}

      {:ok, _oversized, conn} ->
        {:ok, stub_body(conn), Plug.Conn.assign(conn, :raw_body_too_large, true)}

      {:more, _oversized, conn} ->
        {:ok, stub_body(conn), Plug.Conn.assign(conn, :raw_body_too_large, true)}

      {:error, _reason} = error ->
        error
    end
  end

  # Keeps Plug.Parsers from raising on malformed JSON or wasting CPU before
  # the receiver plug rate-limits and verifies signatures.
  defp stub_body(conn) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [type | _] ->
        if String.contains?(String.downcase(type), "json"), do: "{}", else: ""

      [] ->
        ""
    end
  end

  defp dcr_body_limit do
    :goodbase |> Application.fetch_env!(GoodBase.Oauth) |> Keyword.get(:dcr_body_limit, 16_384)
  end
end
