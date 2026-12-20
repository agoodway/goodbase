defmodule GoodBaseWeb.Schemas.ServiceAccountResponse do
  @moduledoc """
  One service account.
  """
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountResponse",
    type: :object,
    required: [:data],
    properties: %{data: GoodBaseWeb.Schemas.ServiceAccount}
  })
end
