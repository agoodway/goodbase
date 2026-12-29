defmodule GoodBaseWeb.Schemas.AdminFeatureFlag do
  @moduledoc """
  A feature flag with its overrides.
  """
  alias GoodBaseWeb.Schemas.AdminFeatureFlagEntry
  alias OpenApiSpex.Schema

  require OpenApiSpex

  @time %Schema{type: :string, format: :"date-time"}
  @id %Schema{type: :string, format: :uuid}
  @enabled %Schema{type: :boolean, description: "Whether the override forces the flag on or off"}

  @accounts %Schema{
    type: :array,
    items: %Schema{
      type: :object,
      required: [:id, :name, :slug, :status, :enabled],
      properties: %{
        id: @id,
        name: %Schema{type: :string},
        slug: %Schema{type: :string},
        status: %Schema{type: :string},
        enabled: @enabled
      }
    }
  }
  @users %Schema{
    type: :array,
    items: %Schema{
      type: :object,
      required: [:id, :email, :enabled],
      properties: %{id: @id, email: %Schema{type: :string}, enabled: @enabled}
    }
  }
  @groups %Schema{
    type: :array,
    items: %Schema{
      type: :object,
      required: [:key, :label, :enabled, :registered],
      properties: %{
        key: %Schema{type: :string},
        label: %Schema{type: :string, nullable: true},
        enabled: @enabled,
        registered: %Schema{
          type: :boolean,
          description: "Whether the product still declares the group"
        }
      }
    }
  }
  @properties Map.merge(AdminFeatureFlagEntry.properties(), %{
                id: @id,
                inserted_at: @time,
                updated_at: @time,
                accounts: @accounts,
                users: @users,
                groups: @groups
              })

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlag",
    type: :object,
    required: Enum.sort(Map.keys(@properties)),
    properties: @properties
  })
end
