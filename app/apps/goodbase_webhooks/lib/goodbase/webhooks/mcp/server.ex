defmodule GoodBase.Webhooks.MCP.Server do
  @moduledoc """
  An MCP server exposing only the webhooks tools (and `whoami`). Serve it with
  `config :goodbase, GoodBase.MCP, server: GoodBase.Webhooks.MCP.Server`, or
  add `GoodBase.Webhooks.MCP.EndpointTools` and
  `GoodBase.Webhooks.MCP.DeliveryTools`, or only the second, to your own
  `GoodBase.MCP.Server`.
  """

  use GoodBase.MCP.Server,
    name: "goodbase-webhooks",
    version: "0.1.0",
    instructions:
      "Call list_webhook_endpoints first. send_test_webhook and redeliver_webhook return a delivery_id at once; poll get_webhook_delivery for the result.",
    components: [
      GoodBase.Webhooks.MCP.EndpointTools,
      GoodBase.Webhooks.MCP.DeliveryTools
    ]
end
