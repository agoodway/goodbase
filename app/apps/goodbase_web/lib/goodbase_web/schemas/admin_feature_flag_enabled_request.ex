defmodule GoodBaseWeb.Schemas.AdminFeatureFlagEnabledRequest do
  @moduledoc """
  The state for a feature flag, or for one of its overrides.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagEnabledRequest",
    type: :object,
    required: [:enabled],
    properties: %{enabled: %Schema{type: :boolean}}
  })
end
