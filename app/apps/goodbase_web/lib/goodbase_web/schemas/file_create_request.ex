defmodule GoodBaseWeb.Schemas.FileCreateRequest do
  @moduledoc """
  JSON request body for `POST /api/v1/files` (multipart `file` upload is also accepted).
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "FileCreateRequest",
    type: :object,
    required: [:filename, :content_base64],
    properties: %{
      filename: %Schema{type: :string, description: "Original filename including extension"},
      content_base64: %Schema{
        type: :string,
        description: "Base64-encoded file contents"
      },
      content_type: %Schema{
        type: :string,
        nullable: true,
        description: "Optional MIME type; inferred from filename when omitted"
      },
      uploader: %Schema{
        type: :string,
        default: "general",
        description: "Registered uploader key (defaults to `general`)"
      },
      metadata: %Schema{
        type: :object,
        additionalProperties: true,
        description: "Optional caller-supplied non-secret metadata"
      }
    }
  })
end
