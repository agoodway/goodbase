defmodule GoodBase.SearchWeb.Schemas.SearchResponse do
  @moduledoc "A flat page for indexed or single-resource search, and groups for multi-resource direct search."
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SearchResponse",
    oneOf: [
      GoodBase.SearchWeb.Schemas.GroupedSearchResponse,
      GoodBase.SearchWeb.Schemas.FlatSearchResponse
    ]
  })
end
