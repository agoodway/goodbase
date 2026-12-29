defmodule GoodBaseWeb.Schemas.AdminSettingsUpdateResponse do
  @moduledoc """
  The response of `PATCH /api/v1/admin/settings`: the settings it changed.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminSettingsUpdateResponse",
    type: :object,
    required: [:data],
    properties: %{data: %Schema{type: :array, items: GoodBaseWeb.Schemas.AdminSetting}}
  })
end
