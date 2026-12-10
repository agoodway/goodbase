defmodule GoodBase.PgRestWeb.Cors do
  @moduledoc """
  PostgREST-aware CORS configuration for `CORSPlug`.

  Allows PostgREST request headers (`Prefer`, `Range`, `Accept-Profile`,
  `Content-Profile`, etc.) and exposes PostgREST response headers
  (`Content-Range`, `Content-Location`, `Location`, `Preference-Applied`,
  `Content-Profile`, `Proxy-Status`, `Retry-After`).

  Origins are resolved per request from `config :goodbase_pgrest, :cors_origins`,
  falling back to `GoodBaseWeb.ApiCors.origins/0`.
  """

  alias GoodBase.PgRest.Config
  alias GoodBaseWeb.ApiCors

  @doc "Options passed to `CORSPlug.init/1`."
  @spec options() :: keyword()
  def options do
    [
      origin: &__MODULE__.origins/0,
      credentials: false,
      methods: ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
      headers: [
        "Authorization",
        "Content-Type",
        "Accept",
        "Prefer",
        "Range",
        "Range-Unit",
        "Accept-Profile",
        "Content-Profile",
        "If-None-Match",
        "If-Match"
      ],
      expose: [
        "Content-Range",
        "Content-Location",
        "Location",
        "Preference-Applied",
        "Content-Profile",
        "Proxy-Status",
        "Retry-After"
      ],
      max_age: 86_400
    ]
  end

  @doc "Allowed browser origins for PgRest requests."
  @spec origins() :: [String.t() | Regex.t()]
  def origins do
    case Config.cors_origins() do
      nil -> ApiCors.origins()
      origins -> origins
    end
  end
end
