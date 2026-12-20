defmodule GoodBaseWeb.Schemas.ServiceAccountListResponse do
  @moduledoc """
  The response of `GET /api/v1/service-accounts`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountListResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Schemas.ServiceAccount},
      next_after: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "Pass as `after` for the next page; null on the last page"
      }
    }
  })
end
