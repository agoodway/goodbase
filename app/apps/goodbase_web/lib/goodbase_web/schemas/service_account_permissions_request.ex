defmodule GoodBaseWeb.Schemas.ServiceAccountPermissionsRequest do
  @moduledoc """
  The body of `PUT /api/v1/service-accounts/{id}/permissions`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountPermissionsRequest",
    type: :object,
    required: [:permissions, :lock_version, :reason],
    properties: %{
      permissions: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "The complete new list; an empty one removes every permission"
      },
      lock_version: %Schema{
        type: :integer,
        minimum: 1,
        description: "The `lock_version` you last read. A newer one answers 409."
      },
      reason: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 200,
        description: "Why you are making this change. Kept in the history."
      }
    }
  })
end
