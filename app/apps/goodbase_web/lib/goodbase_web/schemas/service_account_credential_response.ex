defmodule GoodBaseWeb.Schemas.ServiceAccountCredentialResponse do
  @moduledoc """
  One credential of a service account.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountCredentialResponse",
    type: :object,
    required: [:data],
    properties: %{data: GoodBaseWeb.Schemas.ServiceAccountCredential}
  })
end
