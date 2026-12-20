defmodule GoodBaseWeb.Schemas.ServiceAccountCredentialCreateRequest do
  @moduledoc """
  The body of `POST /api/v1/service-accounts/{id}/credentials`: an API key,
  which needs an expiry, or an OAuth client, which may have one.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountCredentialCreateRequest",
    type: :object,
    required: [:name, :scopes],
    properties: %{
      kind: %Schema{
        type: :string,
        enum: ["api_key", "oauth_client"],
        default: "api_key",
        description:
          "An API key, or an OAuth client for the `client_credentials` grant. An API key " <>
            "also needs `expires_at`."
      },
      name: %Schema{type: :string, minLength: 1, maxLength: 100},
      scopes: %Schema{
        type: :array,
        minItems: 1,
        items: %Schema{type: :string},
        description:
          "What the credential may be used for: `api:read`, `api:write`, `mcp:read`, " <>
            "`mcp:write` or a scope the installation adds. Write does not include read."
      },
      expires_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "When the credential stops working; must be in the future. Required for an API " <>
            "key. An OAuth client without it works until it is revoked."
      }
    }
  })
end
