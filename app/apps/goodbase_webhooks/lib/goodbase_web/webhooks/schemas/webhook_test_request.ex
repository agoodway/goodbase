defmodule GoodBaseWeb.Webhooks.Schemas.WebhookTestRequest do
  @moduledoc """
  Which event type a test send uses.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookTestRequest",
    type: :object,
    required: [:type],
    properties: %{type: %Schema{type: :string, description: "An event type from the catalog"}}
  })
end
