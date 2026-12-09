defmodule GoodBaseWeb.Schemas.NotificationDigestUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/me/notification-digest`. Every field is optional.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationDigestUpdateRequest",
    type: :object,
    additionalProperties: false,
    properties: %{
      cadence: %Schema{type: :string, enum: ["daily", "weekdays", "weekly"]},
      weekday: %Schema{type: :integer, minimum: 1, maximum: 7},
      send_time: %Schema{type: :string, description: "Local `HH:MM` on a quarter hour"},
      time_zone: %Schema{type: :string, minLength: 1, maxLength: 255},
      enabled: %Schema{type: :boolean}
    }
  })
end
