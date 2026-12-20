defmodule UserAppWeb.Schemas.Widget do
  @moduledoc """
  A widget, in the fixture user app's API.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "Widget",
    type: :object,
    required: [:name, :account_id],
    properties: %{
      name: %Schema{type: :string},
      account_id: %Schema{type: :string, format: :uuid}
    }
  })
end
