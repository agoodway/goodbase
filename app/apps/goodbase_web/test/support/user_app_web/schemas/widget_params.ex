defmodule UserAppWeb.Schemas.WidgetParams do
  @moduledoc """
  The body of `POST /api/v1/widgets` in the fixture user app.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "WidgetParams",
    type: :object,
    properties: %{name: %Schema{type: :string}}
  })
end
