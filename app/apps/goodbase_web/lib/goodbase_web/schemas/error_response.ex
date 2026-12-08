defmodule GoodBaseWeb.Schemas.ErrorResponse do
  @moduledoc """
  The body of an API error that is not a validation failure.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ErrorResponse",
    type: :object,
    required: [:errors],
    properties: %{
      errors: %Schema{
        type: :object,
        required: [:detail],
        properties: %{detail: %Schema{type: :string}}
      }
    }
  })
end
