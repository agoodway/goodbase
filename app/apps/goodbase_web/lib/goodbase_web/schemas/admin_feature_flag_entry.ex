defmodule GoodBaseWeb.Schemas.AdminFeatureFlagEntry do
  @moduledoc """
  A row of the feature flag list. A flag that only the product declares has no
  `id` or times yet.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  @shared %{
    name: %Schema{type: :string},
    description: %Schema{type: :string, nullable: true},
    enabled: %Schema{type: :boolean, description: "Whether it is on for everyone"},
    rollout: %Schema{
      type: :object,
      required: [:type, :basis_points, :percentage],
      properties: %{
        type: %Schema{type: :string, enum: ["none", "accounts", "users", "time"]},
        basis_points: %Schema{type: :integer, nullable: true},
        percentage: %Schema{type: :number, nullable: true}
      }
    },
    account_count: %Schema{type: :integer, description: "Accounts with an override"},
    account_allow_count: %Schema{type: :integer},
    account_deny_count: %Schema{type: :integer},
    user_count: %Schema{type: :integer, description: "Users with an override"},
    group_count: %Schema{type: :integer, description: "Groups with an override"}
  }

  @properties Map.merge(@shared, %{
                id: %Schema{type: :string, format: :uuid, nullable: true},
                inserted_at: %Schema{type: :string, format: :"date-time", nullable: true},
                updated_at: %Schema{type: :string, format: :"date-time", nullable: true},
                status: %Schema{
                  type: :string,
                  enum: ["configured", "unconfigured", "unregistered", "past_sunset"],
                  description:
                    "Whether the product declares the flag, someone created it, or both, and " <>
                      "whether its sunset date has passed"
                },
                owner: %Schema{type: :string, nullable: true},
                sunset_on: %Schema{type: :string, format: :date, nullable: true},
                source: %Schema{type: :string, nullable: true}
              })

  @doc "The properties that a list row and a single flag share."
  @spec properties() :: %{atom() => Schema.t()}
  def properties, do: @shared

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagEntry",
    type: :object,
    required: Enum.sort(Map.keys(@properties)),
    properties: @properties
  })
end
