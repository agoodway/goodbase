defmodule GoodBaseWeb.Schemas.UserPreferencesResponse do
  @moduledoc """
  The caller's personal preferences, including their resolved effective time zone.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UserPreferencesResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:time_zone, :effective_time_zone],
        properties: %{
          time_zone: %Schema{
            type: :string,
            nullable: true,
            description: "Personal IANA time zone preference, or null to inherit the account's"
          },
          effective_time_zone: %Schema{
            type: :string,
            description: "Effective IANA time zone (user preference, else account default)"
          }
        }
      }
    }
  })
end
