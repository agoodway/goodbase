defmodule GoodBaseWeb.Webhooks.Schemas.WebhookEndpointUpdateRequest do
  @moduledoc """
  Changes to an endpoint. Turning it on sends its pending deliveries.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookEndpointUpdateRequest",
    type: :object,
    properties: %{
      url: %Schema{type: :string, description: "A public https URL"},
      description: %Schema{type: :string, nullable: true},
      event_types: %Schema{type: :array, items: %Schema{type: :string}, minItems: 1},
      enabled: %Schema{type: :boolean},
      auth_header: %Schema{
        type: :string,
        nullable: true,
        description:
          "A header sent with every delivery, such as `Authorization`. Empty removes it and its value"
      },
      auth_value: %Schema{
        type: :string,
        writeOnly: true,
        description:
          "The header's value, such as `Bearer <token>`. Never returned; omit or leave empty to keep the stored one"
      }
    }
  })
end
