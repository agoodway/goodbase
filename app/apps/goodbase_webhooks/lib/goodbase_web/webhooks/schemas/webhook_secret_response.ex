defmodule GoodBaseWeb.Webhooks.Schemas.WebhookSecretResponse do
  @moduledoc """
  An endpoint's signing secret, and the previous one while it still signs after a rotation.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WebhookSecretResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:secret, :previous_secret, :previous_secret_expires_at],
        properties: %{
          secret: %Schema{type: :string},
          previous_secret: %Schema{type: :string, nullable: true},
          previous_secret_expires_at: %Schema{type: :string, format: :"date-time", nullable: true}
        }
      }
    }
  })
end
