defmodule GoodBase.PaymentsWeb.Router do
  @moduledoc """
  Browser router for `apps/goodbase_payments`, mounting account billing pages
  under `/dashboard/accounts/:account_slug/billing`.

  Enable by adding `payments: GoodBase.PaymentsWeb.Router` under
  `config :goodbase_web, :extra_browser_routers`.
  """
  use GoodBaseWeb.BrowserRouter

  account_scope GoodBase.PaymentsWeb do
    live "/billing", BillingLive, :index
  end

  scope "/dashboard/accounts/:account_slug", GoodBase.PaymentsWeb do
    pipe_through [:browser, :require_authenticated_user, :load_account, :without_root_menu]

    get "/billing/return", CheckoutReturnController, :show
  end
end
