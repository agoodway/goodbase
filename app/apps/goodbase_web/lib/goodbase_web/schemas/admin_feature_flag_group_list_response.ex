defmodule GoodBaseWeb.Schemas.AdminFeatureFlagGroupListResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/feature-flag-groups`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagGroupListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:key, :label, :description],
          properties: %{
            key: %Schema{type: :string},
            label: %Schema{type: :string, nullable: true},
            description: %Schema{type: :string, nullable: true}
          }
        }
      }
    }
  })
end
