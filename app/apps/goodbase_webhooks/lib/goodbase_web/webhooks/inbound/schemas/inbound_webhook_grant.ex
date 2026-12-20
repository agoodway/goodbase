defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookGrant do
  @moduledoc "A service account grant for an account inbound action endpoint."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookGrant",
    type: :object,
    required: [
      :id,
      :endpoint_id,
      :service_account_id,
      :service_account_generation,
      :handler,
      :permissions,
      :inserted_at
    ],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      endpoint_id: %Schema{type: :string, format: :uuid},
      service_account_id: %Schema{type: :string, format: :uuid},
      service_account_generation: %Schema{type: :integer},
      handler: %Schema{type: :string},
      permissions: %Schema{type: :array, items: %Schema{type: :string}},
      created_by_id: %Schema{type: :string, format: :uuid, nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      revoked_at: %Schema{type: :string, format: :"date-time", nullable: true},
      revoked_by_id: %Schema{type: :string, format: :uuid, nullable: true},
      revoke_reason: %Schema{type: :string, nullable: true}
    }
  })
end
