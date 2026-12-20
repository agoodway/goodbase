defmodule GoodBaseWeb.Schemas.NotificationDigestResponse do
  @moduledoc """
  The caller's notification digest schedule in the account.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationDigestResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:cadence, :weekday, :send_time, :time_zone, :enabled, :next_send_at, :active],
        properties: %{
          cadence: %Schema{type: :string, enum: ["daily", "weekdays", "weekly"]},
          weekday: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 7,
            description: "ISO weekday, 1 is Monday; used when weekly"
          },
          send_time: %Schema{type: :string, description: "Local time, `HH:MM` on a quarter hour"},
          time_zone: %Schema{type: :string, description: "IANA time zone name"},
          enabled: %Schema{type: :boolean},
          next_send_at: %Schema{type: :string, format: :"date-time", description: "In UTC"},
          active: %Schema{type: :boolean, description: "Whether a schedule is saved"}
        }
      }
    }
  })
end
