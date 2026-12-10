defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEndpoint do
  @moduledoc "An inbound webhook endpoint, without its signing secret."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEndpoint",
    type: :object,
    required: [:id, :name, :url, :handler, :auth_type, :auth_config, :enabled],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      url: %Schema{type: :string, description: "Public opaque receiver URL"},
      handler: %Schema{type: :string},
      auth_type: %Schema{
        type: :string,
        enum: ["standard_webhooks", "hmac_sha256", "bearer", "header_secret", "custom"]
      },
      auth_config: %Schema{type: :object},
      enabled: %Schema{type: :boolean},
      last_received_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
