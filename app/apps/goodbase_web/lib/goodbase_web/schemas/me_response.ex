defmodule GoodBaseWeb.Schemas.MeResponse do
  @moduledoc """
  The response of `GET /api/v1/me`: who a credential acts as.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "MeResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [
          :principal_kind,
          :user,
          :service_account,
          :credential,
          :account,
          :owner,
          :permissions
        ],
        properties: %{
          principal_kind: %Schema{
            type: :string,
            enum: ["user", "service_account"],
            description: "Whether a user or a service account is calling"
          },
          service_account: %Schema{
            type: :object,
            nullable: true,
            description: "The calling service account, or null for a user",
            required: [:id, :name],
            properties: %{
              id: %Schema{type: :string, format: :uuid},
              name: %Schema{type: :string}
            }
          },
          user: %Schema{
            type: :object,
            nullable: true,
            description: "The calling user, or null for a service account",
            required: [:id, :email, :time_zone],
            properties: %{
              id: %Schema{type: :string, format: :uuid},
              email: %Schema{type: :string, format: :email},
              time_zone: %Schema{
                type: :string,
                nullable: true,
                description: "User's IANA time zone preference, or null to inherit the account's"
              }
            }
          },
          account: %Schema{
            type: :object,
            required: [:id, :name, :slug, :time_zone],
            properties: %{
              id: %Schema{type: :string, format: :uuid},
              name: %Schema{type: :string},
              slug: %Schema{type: :string},
              time_zone: %Schema{
                type: :string,
                description: "Account's default IANA time zone"
              }
            }
          },
          credential: %Schema{
            type: :object,
            description: "The credential that authorized the request",
            required: [:kind, :id, :grant_id, :name, :scopes, :expires_at],
            properties: %{
              kind: %Schema{
                type: :string,
                enum: ["api_key", "oauth_client", "human_oauth"],
                description:
                  "`api_key` for a service account API key, `oauth_client` for a service account's OAuth client, `human_oauth` for a user's OAuth 2.1 access token"
              },
              id: %Schema{type: :string, format: :uuid},
              grant_id: %Schema{
                type: :string,
                format: :uuid,
                nullable: true,
                description:
                  "The user's OAuth grant, the same across token refreshes. Null for a service account"
              },
              name: %Schema{
                type: :string,
                description: "The API key's name, or the OAuth client's"
              },
              scopes: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description:
                  "What the credential may do: `api:read` and `api:write` here. A service account's key may also hold `mcp:read` and `mcp:write` for the account's MCP endpoint"
              },
              expires_at: %Schema{type: :string, format: :"date-time"}
            }
          },
          owner: %Schema{
            type: :boolean,
            description:
              "Whether the user holds the account's Owner role. Always false for a service account"
          },
          permissions: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "The permissions the caller holds in the account"
          }
        }
      }
    }
  })
end
