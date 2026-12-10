defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpointResponse do
  @moduledoc "One inbound webhook endpoint response."
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpoint
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEndpointResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: InboundWebhookEndpoint
    }
  })
end
