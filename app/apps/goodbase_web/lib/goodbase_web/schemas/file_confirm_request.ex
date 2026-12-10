defmodule GoodBaseWeb.Schemas.FileConfirmRequest do
  @moduledoc """
  Optional request body for `POST /api/v1/files/:id/confirm`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "FileConfirmRequest",
    type: :object,
    properties: %{
      metadata: %Schema{
        type: :object,
        additionalProperties: true,
        description: "Additional non-secret metadata merged into the confirmed file"
      }
    }
  })
end
