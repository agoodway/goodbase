defmodule UserAppWeb.ExtraRouter do
  @moduledoc """
  Stand-in router for `config :goodbase_web, :extra_browser_routers` tests.
  """
  use GoodBaseWeb.BrowserRouter

  admin_scope UserAppWeb do
    live "/extra-billing", BillingLive, :index
  end
end
