defmodule GoodBaseWeb.Webhooks.Schemas.WebhookEventTypeListResponse do
  @moduledoc """
  The event types an endpoint can subscribe to, grouped by source.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookEventTypeListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:key, :name, :types],
          properties: %{
            key: %Schema{type: :string, description: "Subscribe to every type with `<key>:*`"},
            name: %Schema{type: :string},
            types: %Schema{
              type: :array,
              items: %Schema{
                type: :object,
                required: [:name, :label, :description, :sample],
                properties: %{
                  name: %Schema{type: :string},
                  label: %Schema{type: :string},
                  description: %Schema{type: :string},
                  sample: %Schema{type: :object, additionalProperties: true}
                }
              }
            }
          }
        }
      }
    }
  })
end
