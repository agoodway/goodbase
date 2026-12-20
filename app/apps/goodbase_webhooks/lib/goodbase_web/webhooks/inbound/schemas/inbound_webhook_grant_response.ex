defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookGrantResponse do
  @moduledoc "One inbound webhook grant response."
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookGrant
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookGrantResponse",
    type: :object,
    required: [:data],
    properties: %{data: InboundWebhookGrant}
  })
end
