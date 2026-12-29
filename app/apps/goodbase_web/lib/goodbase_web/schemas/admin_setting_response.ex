defmodule GoodBaseWeb.Schemas.AdminSettingResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/settings/{key}`.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminSettingResponse",
    type: :object,
    required: [:data],
    properties: %{data: GoodBaseWeb.Schemas.AdminSetting}
  })
end
