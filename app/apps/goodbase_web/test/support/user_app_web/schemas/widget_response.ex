defmodule UserAppWeb.Schemas.WidgetResponse do
  @moduledoc """
  One widget, in the fixture user app's API.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WidgetResponse",
    type: :object,
    required: [:data],
    properties: %{data: UserAppWeb.Schemas.Widget}
  })
end
