defmodule GoodBaseWeb.Schemas.AdminUserListResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/users`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminUserListResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Schemas.AdminUser},
      next_after: %Schema{
        type: :string,
        nullable: true,
        description: "Pass as `after` for the next page; null on the last page"
      }
    }
  })
end
