defmodule GoodBaseWeb.Schemas.NotificationListResponse do
  @moduledoc """
  The response of `GET /api/v1/me/notifications`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationListResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Schemas.Notification},
      next_after: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "Pass as `after` for the next page; null on the last page"
      }
    }
  })
end
