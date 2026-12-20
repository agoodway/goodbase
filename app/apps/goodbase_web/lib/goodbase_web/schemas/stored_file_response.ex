defmodule GoodBaseWeb.Schemas.StoredFileResponse do
  @moduledoc """
  Response envelope wrapping a single `StoredFile`.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "StoredFileResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: GoodBaseWeb.Schemas.StoredFile
    }
  })
end
