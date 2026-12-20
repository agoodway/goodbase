defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpointUpdateRequest do
  @moduledoc "Request body for updating an inbound webhook endpoint."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEndpointUpdateRequest",
    type: :object,
    properties: %{
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean},
      auth_type: %Schema{
        type: :string,
        enum: ["standard_webhooks", "hmac_sha256", "bearer", "header_secret"]
      },
      auth_config: %Schema{type: :object}
    }
  })
end
