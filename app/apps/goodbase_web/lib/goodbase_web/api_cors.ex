defmodule GoodBaseWeb.ApiCors do
  @moduledoc """
  Cross-origin access to the API.

  The allowed origins are `config :goodbase_web, :cors_origins`, read on each
  request so that runtime configuration applies. The API authenticates with a
  bearer key, never a cookie, so credentials are not allowed cross-origin.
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
      headers: ["Authorization", "Content-Type", "Accept"],
      max_age: 86_400
    ]
  end

  @doc """
  The web origins allowed to call the API from a browser.
  """
  @spec origins() :: [String.t()]
  def origins, do: Application.get_env(:goodbase_web, :cors_origins, [])

  @doc false
  def init(action), do: action

  # `CORSPlug` has already answered a real preflight. An OPTIONS request that
  # is not one gets an empty reply.
  @doc false
  def call(conn, :preflight), do: send_resp(conn, 204, "")
end
