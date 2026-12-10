defmodule UserAppWeb.ExtraRouter do
  @moduledoc """
  Stand-in router for `:extra_browser_routers` and keyword-list `:browser_router` tests.
  """
  use GoodBaseWeb.BrowserRouter

  admin_scope UserAppWeb do
    live "/extra-billing", BillingLive, :index
  end
end
