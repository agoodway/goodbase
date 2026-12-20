defmodule GoodBase.SearchWeb.Schemas.GroupedSearchResponse do
  @moduledoc "Several resources sharing one limit. Hits stay in `data`; groups only describe them."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "GroupedSearchResponse",
    type: :object,
    required: [:data, :groups, :partial, :warnings],
    properties: %{
      data: %Schema{type: :array, items: GoodBase.SearchWeb.Schemas.SearchResult},
      groups: %Schema{type: :array, items: GoodBase.SearchWeb.Schemas.SearchGroup},
      partial: %Schema{type: :boolean},
      warnings: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:resource, :reason],
          properties: %{resource: %Schema{type: :string}, reason: %Schema{type: :string}}
        }
      }
    }
  })
end
