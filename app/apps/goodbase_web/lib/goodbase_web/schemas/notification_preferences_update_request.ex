defmodule GoodBaseWeb.Schemas.NotificationPreferencesUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/me/notification-preferences`. A null delivery resets to the default.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationPreferencesUpdateRequest",
    type: :object,
    required: [:entries],
    properties: %{
      entries: %Schema{
        type: :array,
        minItems: 1,
        items: %Schema{
          type: :object,
          required: [:kind, :channel, :delivery],
          properties: %{
            kind: %Schema{type: :string},
            channel: %Schema{type: :string, enum: ["in_app", "email", "push"]},
            delivery: %Schema{
              type: :string,
              enum: ["immediate", "digest", "off"],
              nullable: true,
              description: "`in_app` and `push` take immediate or off; null removes the override"
            }
          }
        }
      }
    }
  })
end
