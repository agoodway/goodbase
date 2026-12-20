defmodule GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookEventResponse do
  @moduledoc "Detailed inbound webhook event with raw body, sanitized headers, and attempts."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "InboundWebhookEventResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [
          :id,
          :endpoint_id,
          :handler,
          :status,
          :attempt_count,
          :received_at,
          :raw_body,
          :headers,
          :attempts
        ],
        properties: %{
          id: %Schema{type: :string, format: :uuid},
          endpoint_id: %Schema{type: :string, format: :uuid},
          grant_id: %Schema{
            type: :string,
            format: :uuid,
            nullable: true,
            description: "Service account grant captured when this event was accepted"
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
          received_at: %Schema{type: :string, format: :"date-time"},
          raw_body: %Schema{type: :string},
          headers: %Schema{type: :object},
          attempts: %Schema{
            type: :array,
            items: %Schema{
              type: :object,
              required: [:attempted_at, :manual, :outcome, :duration_ms],
              properties: %{
                attempted_at: %Schema{type: :string, format: :"date-time"},
                manual: %Schema{type: :boolean},
                outcome: %Schema{type: :string, enum: ["processed", "ignored", "failed"]},
                duration_ms: %Schema{type: :integer},
                error: %Schema{type: :string, nullable: true}
              }
            }
          }
        }
      }
    }
  })
end
