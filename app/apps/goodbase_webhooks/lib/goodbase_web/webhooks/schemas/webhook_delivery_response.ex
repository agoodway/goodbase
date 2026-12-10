defmodule GoodBaseWeb.Webhooks.Schemas.WebhookDeliveryResponse do
  @moduledoc """
  One delivery with its event and every attempt, oldest first. `response_body` is text from the receiver, not to be trusted.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookDeliveryResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        allOf: [
          GoodBaseWeb.Webhooks.Schemas.WebhookDelivery,
          %Schema{
            type: :object,
            required: [:event, :attempts],
            properties: %{
              event: %Schema{
                type: :object,
                required: [:id, :type, :occurred_at, :body],
                properties: %{
                  id: %Schema{type: :string, format: :uuid},
                  type: %Schema{type: :string},
                  occurred_at: %Schema{type: :string, format: :"date-time"},
                  body: %Schema{type: :string, description: "The exact bytes sent and signed"}
                }
              },
              attempts: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  required: [:attempted_at, :manual, :duration_ms],
                  properties: %{
                    attempted_at: %Schema{type: :string, format: :"date-time"},
                    manual: %Schema{type: :boolean},
                    status_code: %Schema{type: :integer, nullable: true},
                    duration_ms: %Schema{type: :integer},
                    error: %Schema{type: :string, nullable: true},
                    response_body: %Schema{
                      type: :string,
                      nullable: true,
                      description: "The first 4 KB the receiver sent back. Untrusted text."
                    }
                  }
                }
              }
            }
          }
        ]
      }
    }
  })
end
