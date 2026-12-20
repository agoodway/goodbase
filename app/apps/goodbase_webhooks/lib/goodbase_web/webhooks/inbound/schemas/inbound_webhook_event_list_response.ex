defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEventListResponse do
  @moduledoc "Paginated list of inbound webhook events."
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEvent
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEventListResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: InboundWebhookEvent},
      next_after: %Schema{type: :string, format: :uuid, nullable: true}
    }
  })
end
