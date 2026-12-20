defmodule GoodBase.SearchWeb.ApiRouter do
  @moduledoc """
  Read-only search routes under `/api/v1/search`, registered through
  `config :goodbase_web, :extra_api_routers` while the app is active. Route
  logging is off so terms, filters and IDs stay out of request logs.
  """
  use GoodBaseWeb.ApiRouter

  scope "/api/v1/search", GoodBase.SearchWeb.Api do
    pipe_through(:api_authenticated)

    get("/resources", SearchController, :resources, log: false)
    post("/", SearchController, :search, log: false)
    post("/suggest", SearchController, :suggest, log: false)
    post("/resolve", SearchController, :resolve, log: false)
    post("/retrieve", SearchController, :retrieve, log: false)
    post("/similar", SearchController, :similar, log: false)
  end
end
