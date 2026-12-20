defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookGrantListResponse do
  @moduledoc "An account inbound endpoint's grants, newest first."
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookGrant
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookGrantListResponse",
    type: :object,
    required: [:data],
    properties: %{data: %Schema{type: :array, items: InboundWebhookGrant}}
  })
end
