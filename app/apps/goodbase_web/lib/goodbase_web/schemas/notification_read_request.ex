defmodule GoodBaseWeb.Schemas.NotificationReadRequest do
  @moduledoc """
  The body of `POST /api/v1/me/notifications/read`: `ids` or `all`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NotificationReadRequest",
    type: :object,
    properties: %{
      ids: %Schema{
        type: :array,
        items: %Schema{type: :string, format: :uuid},
        minItems: 1,
        maxItems: 500
      },
      all: %Schema{type: :boolean, enum: [true]}
    }
  })
end
