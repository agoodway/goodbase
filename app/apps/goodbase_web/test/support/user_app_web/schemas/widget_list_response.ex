defmodule UserAppWeb.Schemas.WidgetListResponse do
  @moduledoc """
  A list of widgets, in the fixture user app's API.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WidgetListResponse",
    type: :object,
    required: [:data],
    properties: %{data: %Schema{type: :array, items: UserAppWeb.Schemas.Widget}}
  })
end
