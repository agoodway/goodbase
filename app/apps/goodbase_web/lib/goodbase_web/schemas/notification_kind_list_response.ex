defmodule GoodBaseWeb.Schemas.NotificationKindListResponse do
  @moduledoc """
  The response of `GET /api/v1/notification-kinds`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationKindListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:name, :label, :description, :source, :permission, :defaults, :allowed],
          properties: %{
            name: %Schema{type: :string},
            label: %Schema{type: :string},
            description: %Schema{type: :string},
            source: %Schema{type: :string, description: "The group the kind belongs to"},
            permission: %Schema{type: :string, nullable: true},
            defaults: %Schema{
              type: :object,
              required: [:in_app, :email],
              properties: %{
                in_app: %Schema{type: :string, enum: ["immediate", "off"]},
                push: %Schema{type: :string, enum: ["immediate", "off"]},
                email: %Schema{type: :string, enum: ["immediate", "digest", "off"]}
              }
            },
            allowed: %Schema{
              type: :boolean,
              description: "Whether the caller's roles let them receive the kind"
            }
          }
        }
      }
    }
  })
end
