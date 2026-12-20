defmodule GoodBaseWeb.Schemas.StoredFile do
  @moduledoc """
  One stored file owned by the account.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "StoredFile",
    type: :object,
    required: [
      :id,
      :uploader,
      :status,
      :storage_provider,
      :filename,
      :content_type,
      :byte_size,
      :visibility,
      :variants,
      :metadata,
      :inserted_at
    ],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      uploader: %Schema{type: :string, description: "Catalog uploader key, such as `general`"},
      status: %Schema{type: :string, enum: ["pending", "ready", "deleted"]},
      storage_provider: %Schema{
        type: :string,
        description:
          "Storage backend holding the object (`local`, `s3`, `r2`, `tigris`, `custom`, `memory`)"
      },
      filename: %Schema{type: :string, description: "Sanitized original filename"},
      content_type: %Schema{type: :string, description: "MIME type"},
      byte_size: %Schema{type: :integer, minimum: 0},
      visibility: %Schema{type: :string, enum: ["private", "public"]},
      etag: %Schema{type: :string, nullable: true},
      checksum_sha256: %Schema{type: :string, nullable: true},
      variants: %Schema{
        type: :object,
        additionalProperties: %Schema{
          type: :object,
          properties: %{
            content_type: %Schema{type: :string, nullable: true},
            byte_size: %Schema{type: :integer, nullable: true}
          }
        },
        description: "Generated Waffle variants keyed by version name"
      },
      metadata: %Schema{
        type: :object,
        additionalProperties: true,
        description: "Caller-supplied non-secret metadata"
      },
      uploaded_by_id: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "The user who uploaded the file"
      },
      uploaded_by_service_account_id: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "The service account that uploaded the file"
      },
      confirmed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
