defmodule GoodBaseWeb.Schemas.AdminFeatureFlagUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/admin/feature-flags/{name}`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagUpdateRequest",
    type: :object,
    required: [:description],
    properties: %{description: %Schema{type: :string, nullable: true, maxLength: 500}}
  })
end
