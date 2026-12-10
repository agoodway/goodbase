defmodule GoodBaseWeb.Webhooks.Schemas.WebhookDeliveryListResponse do
  @moduledoc """
  Deliveries, newest first.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookDeliveryListResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Webhooks.Schemas.WebhookDelivery},
      next_after: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "Pass as `after` for the next page; null on the last page"
      }
    }
  })
end
