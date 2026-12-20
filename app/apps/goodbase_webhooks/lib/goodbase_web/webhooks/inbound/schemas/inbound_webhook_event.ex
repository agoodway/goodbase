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
      grant_id: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "Grant the event was accepted under; retries and replays run as it"
      },
      plugin_id: %Schema{type: :string, nullable: true},
      plugin_activation: %Schema{type: :string, nullable: true},
      plugin_capability: %Schema{type: :string, nullable: true},
      plugin_contract_id: %Schema{type: :string, nullable: true},
      availability: %Schema{type: :string},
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
