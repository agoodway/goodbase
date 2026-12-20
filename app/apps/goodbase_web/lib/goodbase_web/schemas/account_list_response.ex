defmodule GoodBaseWeb.Schemas.AccountListResponse do
  @moduledoc """
  The response of `GET /api/v1/accounts`: active accounts accessible to the caller.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AccountListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:id, :name, :slug, :time_zone, :owner],
          properties: %{
            id: %Schema{type: :string, format: :uuid},
            name: %Schema{type: :string},
            slug: %Schema{type: :string},
            time_zone: %Schema{
              type: :string,
              description: "Account's default IANA time zone"
            },
            owner: %Schema{
              type: :boolean,
              description: "Whether the caller holds the account's Owner role"
            }
          }
        }
      }
    }
  })
end
