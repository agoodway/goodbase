defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpointCreatedResponse do
  @moduledoc "A newly created inbound webhook endpoint with its signing secret, shown once."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEndpointCreatedResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:id, :name, :url, :handler, :auth_type, :auth_config, :enabled, :secret],
        properties: %{
          id: %Schema{type: :string, format: :uuid},
          name: %Schema{type: :string},
          description: %Schema{type: :string, nullable: true},
          url: %Schema{type: :string},
          plugin_id: %Schema{type: :string, nullable: true},
          plugin_activation: %Schema{type: :string, nullable: true},
          plugin_capability: %Schema{type: :string, nullable: true},
          plugin_contract_id: %Schema{type: :string, nullable: true},
          availability: %Schema{type: :string},
          handler: %Schema{type: :string},
          auth_type: %Schema{
            type: :string,
            enum: ["standard_webhooks", "hmac_sha256", "bearer", "header_secret", "custom"]
          },
          auth_config: %Schema{type: :object},
          enabled: %Schema{type: :boolean},
          current_grant_id: %Schema{
            type: :string,
            format: :uuid,
            nullable: true,
            description: "Current service account grant for an account action endpoint"
          },
          last_received_at: %Schema{type: :string, format: :"date-time", nullable: true},
          inserted_at: %Schema{type: :string, format: :"date-time"},
          updated_at: %Schema{type: :string, format: :"date-time"},
          secret: %Schema{type: :string}
        }
      }
    }
  })
end
