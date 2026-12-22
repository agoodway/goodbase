defmodule GoodBaseWeb.Webhooks.Schemas.WebhookEndpoint do
  @moduledoc """
  A webhook endpoint, without its signing secret.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookEndpoint",
    type: :object,
    required: [:id, :url, :event_types, :enabled],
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
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
