defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookSecretRotateRequest do
  @moduledoc "Optional request body for rotating an inbound webhook endpoint's secret."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookSecretRotateRequest",
    type: :object,
    properties: %{
      secret: %Schema{
        type: :string,
        nullable: true,
        description: "Optional provider-issued secret; omit to generate one"
      },
      overlap_hours: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 168,
        description: "Hours the old secret stays valid (default 24; 0 revokes immediately)"
      }
    }
  })
end
