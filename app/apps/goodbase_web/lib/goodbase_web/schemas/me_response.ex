defmodule GoodBaseWeb.Schemas.MeResponse do
  @moduledoc """
  The response of `GET /api/v1/me`: who an API key acts as.
  """
  alias GoodBase.Accounts.ApiKey
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "MeResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:user, :account, :api_key, :owner, :permissions],
        properties: %{
          user: %Schema{
            type: :object,
            required: [:id, :email],
            properties: %{
              id: %Schema{type: :string, format: :uuid},
              email: %Schema{type: :string, format: :email}
            }
          },
          account: %Schema{
            type: :object,
            required: [:id, :name, :slug],
            properties: %{
              id: %Schema{type: :string, format: :uuid},
              name: %Schema{type: :string},
              slug: %Schema{type: :string}
            }
          },
          api_key: %Schema{
            type: :object,
            required: [:id, :name, :scopes],
            properties: %{
              id: %Schema{type: :string, format: :uuid},
              name: %Schema{type: :string},
              scopes: %Schema{
                type: :array,
                items: %Schema{type: :string, enum: ApiKey.scopes()},
                description: "What the key may do: `api:read`, `api:write`, or both"
              },
              expires_at: %Schema{type: :string, format: :"date-time", nullable: true}
            }
          },
          owner: %Schema{
            type: :boolean,
            description: "Whether the user holds the account's Owner role"
          },
          permissions: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "The permissions the user holds in the account"
          }
        }
      }
    }
  })
end
