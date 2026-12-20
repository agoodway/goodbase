defmodule GoodBaseWeb.Schemas.NotificationPreferencesResponse do
  @moduledoc """
  The caller's effective notification preferences in the account.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationPreferencesResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:kind, :allowed, :in_app, :email],
          properties: %{
            kind: %Schema{type: :string},
            allowed: %Schema{type: :boolean},
            push: %Schema{
              type: :object,
              required: [:delivery, :source],
              properties: %{
                delivery: %Schema{type: :string, enum: ["immediate", "off"]},
                source: %Schema{type: :string, enum: ["default", "override"]}
              }
            },
            in_app: %Schema{
              type: :object,
              required: [:delivery, :source],
              properties: %{
                delivery: %Schema{type: :string, enum: ["immediate", "digest", "off"]},
                source: %Schema{type: :string, enum: ["default", "override"]}
              }
            },
            email: %Schema{
              type: :object,
              required: [:delivery, :source],
              properties: %{
                delivery: %Schema{type: :string, enum: ["immediate", "digest", "off"]},
                source: %Schema{type: :string, enum: ["default", "override"]}
              }
            }
          }
        }
      }
    }
  })
end
