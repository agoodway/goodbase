defmodule GoodBaseWeb.Schemas.AccountSettingsResponse do
  @moduledoc """
  The account's default settings.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AccountSettingsResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:time_zone],
        properties: %{
          time_zone: %Schema{
            type: :string,
            description: "Account's default IANA time zone name"
          }
        }
      }
    }
  })
end
