defmodule GoodBaseWeb.Schemas.AdminSettingListResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/settings`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminSettingListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:key, :name, :settings],
          properties: %{
            key: %Schema{type: :string},
            name: %Schema{type: :string},
            settings: %Schema{type: :array, items: GoodBaseWeb.Schemas.AdminSetting}
          }
        }
      }
    }
  })
end
