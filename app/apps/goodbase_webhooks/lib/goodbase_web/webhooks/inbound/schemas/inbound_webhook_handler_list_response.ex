defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookHandlerListResponse do
  @moduledoc "Registered inbound webhook handlers."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookHandlerListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:key, :name, :description, :scope, :verifier_mode, :auth_config],
          properties: %{
            plugin_id: %Schema{type: :string, nullable: true},
            plugin_activation: %Schema{type: :string, nullable: true},
            plugin_capability: %Schema{type: :string, nullable: true},
            plugin_contract_id: %Schema{type: :string, nullable: true},
            key: %Schema{type: :string},
            name: %Schema{type: :string},
            description: %Schema{type: :string},
            scope: %Schema{type: :string, enum: ["installation", "account", "both"]},
            verifier_mode: %Schema{type: :string, enum: ["pinned", "configurable"]},
            auth_type: %Schema{
              type: :string,
              enum: ["standard_webhooks", "hmac_sha256", "bearer", "header_secret", "custom"],
              nullable: true
            },
            auth_config: %Schema{type: :object},
            action: %Schema{type: :boolean, description: "Backed by a Jido action"},
            permissions: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "Permissions a service account grant must carry for account events"
            }
          }
        }
      }
    }
  })
end
