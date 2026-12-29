defmodule GoodBaseWeb.Schemas.AdminFeatureFlagResponse do
  @moduledoc """
  A single feature flag, as every route that reads or changes one returns it.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagResponse",
    type: :object,
    required: [:data],
    properties: %{data: GoodBaseWeb.Schemas.AdminFeatureFlag}
  })
end
