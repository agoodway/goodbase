defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpointRequest do
  @moduledoc "Request body for creating an inbound webhook endpoint."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEndpointRequest",
    type: :object,
    required: [:name, :handler],
    properties: %{
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      handler: %Schema{type: :string},
      auth_type: %Schema{
        type: :string,
        enum: ["standard_webhooks", "hmac_sha256", "bearer", "header_secret"],
        description: "Used only for handlers with `verifier_mode: configurable`"
      },
      auth_config: %Schema{type: :object},
      service_account_id: %Schema{
        type: :string,
        format: :uuid,
        description:
          "Required for account action handlers, rejected otherwise: the service account " <>
            "the action runs as"
      },
      secret: %Schema{
        type: :string,
        nullable: true,
        description: "Optional provider-issued secret; omit to generate one automatically"
      }
    }
  })
end
