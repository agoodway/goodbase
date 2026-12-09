defmodule UserAppWeb.Router do
  @moduledoc """
  A user app's browser router, as a cloner would write it: a stand-in that
  proves `GoodBaseWeb.BrowserRouter` without a real user app. Tests name it
  with `config :goodbase_web, :browser_router`.
  """
  use GoodBaseWeb.BrowserRouter

  account_scope UserAppWeb do
    live "/widgets", WidgetsLive, :index
  end

  admin_scope UserAppWeb do
    live "/billing", BillingLive, :index
  end

  # Never reached: outside /dashboard and /admin, which is all the upstream
  # router sends here.
  scope "/elsewhere", UserAppWeb do
    pipe_through :browser

    live "/widgets", WidgetsLive, :index
  end
end
