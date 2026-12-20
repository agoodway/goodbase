defmodule GoodBaseWeb.Schemas.FileUrlResponse do
  @moduledoc """
  Response body for `GET /api/v1/files/:id/url`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "FileUrlResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:url, :expires_in, :disposition],
        properties: %{
          url: %Schema{type: :string, description: "Absolute download or view URL"},
          expires_in: %Schema{
            type: :integer,
            nullable: true,
            description: "Lifetime in seconds for signed URLs; null for public URLs"
          },
          disposition: %Schema{
            type: :string,
            enum: ["inline", "attachment"],
            description: "Effective Content-Disposition applied to the response"
          }
        }
      }
    }
  })
end
