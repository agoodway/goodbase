defmodule GoodBaseWeb.Schemas.AccountSettingsUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/account/settings`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AccountSettingsUpdateRequest",
    type: :object,
    additionalProperties: false,
    properties: %{
      time_zone: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 255,
        description: "Account's default IANA time zone name"
      }
    }
  })
end
