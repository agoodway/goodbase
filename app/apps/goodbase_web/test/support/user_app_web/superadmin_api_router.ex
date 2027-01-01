defmodule UserAppWeb.SuperadminApiRouter do
  @moduledoc false
  use GoodBaseWeb.ApiRouter

  scope "/api/v1", UserAppWeb.Api do
    pipe_through :api_authenticated

    get "/admin/check", AdminCheckController, :index
    post "/admin/check", AdminCheckController, :create
    get "/admin/account", AdminCheckController, :account
  end
end
