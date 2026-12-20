defmodule GoodBaseWeb.Schemas.ServiceAccountCredential do
  @moduledoc """
  A credential of a service account, without its secret.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountCredential",
    type: :object,
    required: [
      :id,
      :service_account_id,
      :kind,
      :name,
      :scopes,
      :secret_prefix,
      :oauth_client_id,
      :status,
      :expires_at,
      :last_used_at,
      :created_by_user_id,
      :revoked_by_user_id,
      :revoked_at,
      :inserted_at
    ],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      service_account_id: %Schema{type: :string, format: :uuid},
      kind: %Schema{type: :string, enum: ["api_key", "oauth_client"]},
      name: %Schema{type: :string},
      scopes: %Schema{type: :array, items: %Schema{type: :string}},
      secret_prefix: %Schema{
        type: :string,
        description: "The first characters of the secret, to tell credentials apart"
      },
      oauth_client_id: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "The `client_id` of an OAuth client; null for an API key"
      },
      status: %Schema{
        type: :string,
        enum: ["active", "revoked"],
        description: "An expired credential stays `active`; compare `expires_at` with the time"
      },
      expires_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_used_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "Updated at most once a minute; null if never used"
      },
      created_by_user_id: %Schema{type: :string, format: :uuid, nullable: true},
      revoked_by_user_id: %Schema{type: :string, format: :uuid, nullable: true},
      revoked_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
