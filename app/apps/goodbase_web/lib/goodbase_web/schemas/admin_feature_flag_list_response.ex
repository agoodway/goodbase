defmodule GoodBaseWeb.Schemas.AdminFeatureFlagListResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/feature-flags`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Schemas.AdminFeatureFlagEntry}
    }
  })
end
