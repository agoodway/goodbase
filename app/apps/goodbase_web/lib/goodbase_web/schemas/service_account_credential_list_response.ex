defmodule GoodBaseWeb.Schemas.ServiceAccountCredentialListResponse do
  @moduledoc """
  The response of `GET /api/v1/service-accounts/{id}/credentials`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountCredentialListResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{type: :array, items: GoodBaseWeb.Schemas.ServiceAccountCredential}
    }
  })
end
