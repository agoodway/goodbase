defmodule GoodBase.SearchWeb.Schemas.FlatSearchResponse do
  @moduledoc "Indexed or single-resource results, continued with the top-level `next_after`."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "FlatSearchResponse",
    type: :object,
    required: [:data, :next_after],
    properties: %{
      data: %Schema{type: :array, items: GoodBase.SearchWeb.Schemas.SearchResult},
      next_after: %Schema{type: :string, nullable: true}
    }
  })
end
