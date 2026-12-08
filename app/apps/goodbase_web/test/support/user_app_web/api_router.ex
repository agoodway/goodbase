defmodule UserAppWeb.ApiRouter do
  @moduledoc """
  A user app's API router, as a cloner would write it: a stand-in that proves
  `GoodBaseWeb.ApiRouter` without a real user app. Tests name it with
  `config :goodbase_web, :api_router`.
  """
  use GoodBaseWeb.ApiRouter

  scope "/api/v1", UserAppWeb.Api do
    pipe_through :api_authenticated

    get "/widgets", WidgetController, :index
  end

  scope "/api/v1", UserAppWeb.Api do
    pipe_through :api_write

    post "/widgets", WidgetController, :create
  end

  # Never reached: the upstream route with the same verb and path wins.
  scope "/api/v1", UserAppWeb.Api do
    pipe_through :api_authenticated

    get "/me", WidgetController, :index
  end

  # Never reached: outside /api/v1, which is all the upstream router forwards.
  scope "/elsewhere", UserAppWeb.Api do
    get "/widgets", WidgetController, :index
  end
end
