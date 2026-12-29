defmodule GoodBaseWeb.Schemas.AdminFeatureFlagCreateRequest do
  @moduledoc """
  The body of `POST /api/v1/admin/feature-flags`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminFeatureFlagCreateRequest",
    type: :object,
    required: [:name],
    properties: %{
      name: %Schema{type: :string, maxLength: 60, pattern: "^[a-z][a-z0-9_]*$"},
      description: %Schema{
        type: :string,
        nullable: true,
        maxLength: 500,
        description: "Without one, the description the product declares, if any"
      },
      enabled: %Schema{type: :boolean, default: false}
    },
    example: %{name: "new_checkout", description: "The redesigned checkout"}
  })
end
