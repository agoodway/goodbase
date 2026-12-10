defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEvent do
  @moduledoc "An inbound webhook event summary."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEvent",
    type: :object,
    required: [:id, :endpoint_id, :handler, :status, :attempt_count, :received_at],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      endpoint_id: %Schema{type: :string, format: :uuid},
      handler: %Schema{type: :string},
      external_id: %Schema{type: :string, nullable: true},
      event_type: %Schema{type: :string, nullable: true},
      status: %Schema{type: :string, enum: ["pending", "processed", "ignored", "failed"]},
      attempt_count: %Schema{type: :integer},
      next_attempt_at: %Schema{type: :string, format: :"date-time", nullable: true},
      processed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_error: %Schema{type: :string, nullable: true},
      received_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
