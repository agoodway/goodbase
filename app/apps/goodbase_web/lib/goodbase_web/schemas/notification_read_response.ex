defmodule GoodBaseWeb.Schemas.NotificationReadResponse do
  @moduledoc """
  The response of `POST /api/v1/me/notifications/read`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationReadResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:read_count],
        properties: %{read_count: %Schema{type: :integer, minimum: 0}}
      }
    }
  })
end
