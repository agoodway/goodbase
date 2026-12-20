defmodule GoodBaseWeb.ApiCors do
  @moduledoc """
  Cross-origin access to the API.

  The allowed origins are `config :goodbase_web, :cors_origins`, read on each
  request so that runtime configuration applies. The API authenticates with a
  bearer key, never a cookie, so credentials are not allowed cross-origin.

  `Idempotency-Key` is allowed because an operation's `x-goodbase` metadata may
  declare it, and generated clients then send it from the browser.
  """
  import Plug.Conn

  @doc """
  The options the router gives `CORSPlug`.
  """
  @spec options() :: keyword()
  def options do
    [
      origin: &__MODULE__.origins/0,
      credentials: false,
      methods: ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
      headers:
        ["Authorization", "Content-Type", "Accept", "X-Goodbase-Account", "Idempotency-Key"] ++
          Application.get_env(:goodbase_web, :cors_headers, []),
      expose: Application.get_env(:goodbase_web, :cors_expose_headers, []),
      max_age: 86_400
    ]
  end

  @doc """
  The web origins allowed to call the API from a browser.
  """
  @spec origins() :: [String.t()]
  def origins, do: Application.get_env(:goodbase_web, :cors_origins, [])

  @doc """
  WebSocket `check_origin` callback for `GoodBaseWeb.ApiSocket`. Allows any
  origin configured in `:cors_origins` as well as the endpoint's own origin.
  """
  @spec check_origin?(URI.t()) :: boolean()
  def check_origin?(%URI{} = uri) do
    case normalize_origin(uri) do
      nil ->
        false

      origin ->
        allowed =
          [GoodBaseWeb.Endpoint.url() | origins()]
          |> Enum.map(&normalize_origin/1)
          |> Enum.reject(&is_nil/1)

        origin in allowed
    end
  end

  def check_origin?(_), do: false

  defp normalize_origin(%URI{scheme: scheme, host: host, port: port})
       when is_binary(scheme) and is_binary(host) and host != "" do
    scheme = String.downcase(scheme)
    host = String.downcase(host)
    default_port = default_port(scheme)

    if is_integer(port) and port != default_port do
      "#{scheme}://#{host}:#{port}"
    else
      "#{scheme}://#{host}"
    end
  end

  defp normalize_origin(origin) when is_binary(origin) do
    origin |> URI.parse() |> normalize_origin()
  end

  defp normalize_origin(_), do: nil

  defp default_port("http"), do: 80
  defp default_port("https"), do: 443
  defp default_port(_), do: nil

  @doc false
  def init(action), do: action

  # `CORSPlug` has already answered a real preflight. An OPTIONS request that
  # is not one gets an empty reply.
  @doc false
  def call(conn, :cors), do: CORSPlug.call(conn, CORSPlug.init(options()))
  def call(conn, :preflight), do: send_resp(conn, 204, "")
end
