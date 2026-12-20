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

  account_scope UserAppWeb, layout: :editor do
    live "/widgets/edit", WidgetsLive, :index
  end

  account_scope UserAppWeb, layout: :default do
    live "/widgets/stock", WidgetsLive, :index
  end

  account_scope UserAppWeb do
    live "/widgets/more", WidgetsLive, :index
  end

  account_scope UserAppWeb, layout: :editor do
    live "/widgets/another-editor", WidgetsLive, :index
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
