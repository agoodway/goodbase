defmodule GoodBaseWeb.Schemas.FilePresignResponse do
  @moduledoc """
  Response body for `POST /api/v1/files/presign`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "FilePresignResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:file, :upload],
        properties: %{
          file: GoodBaseWeb.Schemas.StoredFile,
          upload: %Schema{
            type: :object,
            required: [:method, :url, :headers, :expires_in],
            properties: %{
              method: %Schema{type: :string, enum: ["PUT"]},
              url: %Schema{type: :string, description: "Presigned PUT URL"},
              headers: %Schema{
                type: :object,
                additionalProperties: %Schema{type: :string},
                description: "Headers that must be sent on the PUT request"
              },
              expires_in: %Schema{type: :integer, description: "URL lifetime in seconds"}
            }
          }
        }
      }
    }
  })
end
