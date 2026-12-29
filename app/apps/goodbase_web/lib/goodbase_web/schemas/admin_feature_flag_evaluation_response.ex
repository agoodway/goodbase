defmodule GoodBaseWeb.Schemas.AdminFeatureFlagEvaluationResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/feature-flags/{name}/evaluation`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagEvaluationResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:flag_name, :enabled, :reason, :score, :account_slug, :user_email],
        properties: %{
          flag_name: %Schema{type: :string},
          enabled: %Schema{type: :boolean},
          reason: %Schema{
            type: :string,
            description:
              "What decided: `missing`, `default`, `global`, or `user_override:`, " <>
                "`account_override:`, `group:`, `rollout:` or `rollout_excluded:` with details"
          },
          score: %Schema{
            type: :integer,
            nullable: true,
            description: "The target's place in an account or user rollout, 0 to 9999"
          },
          account_slug: %Schema{type: :string, nullable: true},
          user_email: %Schema{type: :string, nullable: true}
        }
      }
    }
  })
end
