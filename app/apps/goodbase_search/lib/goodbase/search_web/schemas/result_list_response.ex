defmodule GoodBase.SearchWeb.Schemas.ResultListResponse do
  @moduledoc "Suggestions or resolved records, in order."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ResultListResponse",
    type: :object,
    required: [:data],
    properties: %{data: %Schema{type: :array, items: GoodBase.SearchWeb.Schemas.SearchResult}}
  })
end
