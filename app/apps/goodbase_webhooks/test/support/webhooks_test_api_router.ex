defmodule WebhooksTestWeb.ApiRouter do
  @moduledoc "A product's API router that turns the webhooks API on."
  use GoodBaseWeb.ApiRouter

  import GoodBaseWeb.Webhooks.Routes

  webhook_api_routes()
  inbound_webhook_api_routes()
  account_inbound_webhook_api_routes()
end
