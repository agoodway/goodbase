defmodule GoodBaseWeb.Webhooks.Schemas.WebhookDelivery do
  @moduledoc """
  One event's delivery to one endpoint.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookDelivery",
    type: :object,
    required: [:id, :endpoint_id, :event_id, :event_type, :status, :attempt_count],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      endpoint_id: %Schema{type: :string, format: :uuid},
      event_id: %Schema{type: :string, format: :uuid, description: "Also the `webhook-id` header"},
      event_type: %Schema{type: :string},
      test: %Schema{type: :boolean, description: "Sent with the test action"},
      status: %Schema{type: :string, enum: ["pending", "succeeded", "failed"]},
      attempt_count: %Schema{type: :integer, description: "Scheduled attempts made, up to 8"},
      next_attempt_at: %Schema{type: :string, format: :"date-time", nullable: true},
      delivered_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_status_code: %Schema{type: :integer, nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
