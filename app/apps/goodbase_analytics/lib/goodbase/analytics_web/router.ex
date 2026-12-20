defmodule GoodBase.AnalyticsWeb.Router do
  @moduledoc """
  The analytics pages, a browser router named in `config :goodbase_web,
  :extra_browser_routers` (see `GoodBaseWeb.BrowserRouter`).
  """
  use GoodBaseWeb.BrowserRouter

  account_scope GoodBase.AnalyticsWeb do
    live("/analytics", AccountLive, :index)
  end

  admin_scope GoodBase.AnalyticsWeb do
    live("/analytics", AdminLive, :index)
  end
end
