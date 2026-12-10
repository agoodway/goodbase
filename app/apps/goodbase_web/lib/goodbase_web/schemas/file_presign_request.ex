defmodule GoodBaseWeb.Schemas.FilePresignRequest do
  @moduledoc """
  Request body for `POST /api/v1/files/presign`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "FilePresignRequest",
    type: :object,
    required: [:filename, :content_type, :byte_size],
    properties: %{
      filename: %Schema{type: :string, description: "Filename including extension"},
      content_type: %Schema{type: :string, description: "MIME type sent on the PUT request"},
      byte_size: %Schema{type: :integer, minimum: 1, description: "Exact file size in bytes"},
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
