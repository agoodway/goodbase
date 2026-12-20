defmodule GoodBaseWeb.Schemas.UserPreferencesUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/me/preferences`. Pass `null` or `""` for
  `time_zone` to clear the personal preference and inherit the account default.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UserPreferencesUpdateRequest",
    type: :object,
    additionalProperties: false,
    properties: %{
      time_zone: %Schema{
        type: :string,
        nullable: true,
        maxLength: 255,
        description: "IANA time zone name, or null to inherit the account's default"
      }
    }
  })
end
