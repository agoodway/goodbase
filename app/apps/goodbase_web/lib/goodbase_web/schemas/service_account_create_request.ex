defmodule GoodBaseWeb.Schemas.ServiceAccountCreateRequest do
  @moduledoc """
  The body of `POST /api/v1/service-accounts`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountCreateRequest",
    type: :object,
    required: [:name, :purpose],
    properties: %{
      name: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 100,
        description: "Unique among the account's service accounts that are not revoked"
      },
      purpose: %Schema{type: :string, minLength: 1, maxLength: 500}
    }
  })
end
