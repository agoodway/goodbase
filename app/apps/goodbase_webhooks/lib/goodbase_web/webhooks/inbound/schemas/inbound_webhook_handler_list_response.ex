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
          required: [:key, :name, :description, :verifier_mode, :auth_config],
          properties: %{
            key: %Schema{type: :string},
            name: %Schema{type: :string},
            description: %Schema{type: :string},
            verifier_mode: %Schema{type: :string, enum: ["pinned", "configurable"]},
            auth_type: %Schema{
              type: :string,
              enum: ["standard_webhooks", "hmac_sha256", "bearer", "header_secret", "custom"],
              nullable: true
            },
            auth_config: %Schema{type: :object}
          }
        }
      }
    }
  })
end
