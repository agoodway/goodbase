defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpointListResponse do
  @moduledoc "List of inbound webhook endpoints."
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpoint
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEndpointListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{type: :array, items: InboundWebhookEndpoint}
    }
  })
end
