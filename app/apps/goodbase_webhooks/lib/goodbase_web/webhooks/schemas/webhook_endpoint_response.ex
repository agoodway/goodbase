defmodule GoodBaseWeb.Webhooks.Schemas.WebhookEndpointResponse do
  @moduledoc """
  One webhook endpoint.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookEndpointResponse",
    type: :object,
    required: [:data],
    properties: %{data: GoodBaseWeb.Webhooks.Schemas.WebhookEndpoint}
  })
end
