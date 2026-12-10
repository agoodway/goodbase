defmodule GoodBaseWeb.Webhooks.Schemas.WebhookEndpointListResponse do
  @moduledoc """
  The account's webhook endpoints.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookEndpointListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Webhooks.Schemas.WebhookEndpoint}
    }
  })
end
