defmodule GoodBaseWeb.Schemas.ValidationErrorResponse do
  @moduledoc """
  The body of a 422: the fields or entries that are wrong.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ValidationErrorResponse",
    type: :object,
    required: [:errors],
    properties: %{
      errors: %Schema{
        type: :object,
        additionalProperties: true,
        description: "Field name to messages, or `entries`: a list of `{index, field, message}`"
      }
    }
  })
end
