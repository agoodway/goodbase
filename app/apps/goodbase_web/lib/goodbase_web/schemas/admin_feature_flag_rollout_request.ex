defmodule GoodBaseWeb.Schemas.AdminFeatureFlagRolloutRequest do
  @moduledoc """
  The body of `PUT /api/v1/admin/feature-flags/{name}/rollout`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagRolloutRequest",
    type: :object,
    required: [:type],
    properties: %{
      type: %Schema{
        type: :string,
        enum: ["none", "accounts", "users", "time"],
        description: "`none` clears the rollout. `time` picks at random on every check"
      },
      percentage: %Schema{
        type: :number,
        minimum: 0.01,
        maximum: 99.99,
        description: "Required unless `type` is `none`"
      }
    },
    example: %{type: "accounts", percentage: 25}
  })
end
