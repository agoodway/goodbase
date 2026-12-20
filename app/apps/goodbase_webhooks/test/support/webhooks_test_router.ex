defmodule WebhooksTestWeb.Router do
  @moduledoc """
  A product's browser router that turns webhooks on, as the README shows.
  Its `account_scope` alias proves the routes keep their own module names.
  Tests name it with `config :goodbase_web, :browser_router`.
  """
  use GoodBaseWeb.BrowserRouter

  import GoodBaseWeb.Webhooks.Routes

  account_scope SomeProductWeb do
    account_inbound_webhook_routes()
    webhook_routes()
  end

  admin_scope SomeProductWeb.Admin do
    inbound_webhook_admin_routes()
  end
end
