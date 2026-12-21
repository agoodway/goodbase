defmodule GoodBaseWeb.Webhooks.Schemas.WebhookEndpointCreatedResponse do
  @moduledoc """
  A new endpoint with its signing secret, which this response shows once.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookEndpointCreatedResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:id, :url, :event_types, :enabled, :secret],
        properties: %{
          id: %Schema{type: :string, format: :uuid},
          url: %Schema{type: :string, description: "Where events are sent"},
          description: %Schema{type: :string, nullable: true},
          event_types: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "Type names, or `<source>:*` for every type of a source"
          },
          enabled: %Schema{type: :boolean},
          disabled_reason: %Schema{
            type: :string,
            enum: ["gone", "failing", "manual"],
            nullable: true,
            description:
              "Why the endpoint is off: it answered 410, failed for 5 days, or was turned off"
          },
          disabled_at: %Schema{type: :string, format: :"date-time", nullable: true},
          failing_since: %Schema{type: :string, format: :"date-time", nullable: true},
          auth_header: %Schema{
            type: :string,
            nullable: true,
            description: "The extra header sent with every delivery, if any"
          },
          auth_value_set: %Schema{
            type: :boolean,
            description: "Whether that header has a value; the value itself is never returned"
          },
          inserted_at: %Schema{type: :string, format: :"date-time"},
          updated_at: %Schema{type: :string, format: :"date-time"},
          secret: %Schema{type: :string, description: "The `whsec_` signing secret"}
        }
      }
    }
  })
end
