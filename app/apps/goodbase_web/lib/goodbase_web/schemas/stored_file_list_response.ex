defmodule GoodBaseWeb.Schemas.StoredFileListResponse do
  @moduledoc """
  The response of `GET /api/v1/files`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "StoredFileListResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Schemas.StoredFile},
      next_after: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "Pass as `after` for the next page; null on the last page"
      }
    }
  })
end
