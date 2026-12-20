defmodule GoodBase.SearchWeb.Schemas.SuggestRequest do
  @moduledoc "Typeahead for one resource."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SuggestRequest",
    type: :object,
    additionalProperties: false,
    required: [:resource],
    properties: %{
      resource: %Schema{type: :string},
      q: %Schema{type: :string},
      limit: %Schema{type: :integer, minimum: 1, description: "Default `limits.suggest_default`"},
      min_chars: %Schema{type: :integer, minimum: 1},
      highlight: %Schema{type: :boolean},
      profile: %Schema{
        type: :string,
        description: "A profile the resource declares; `typeahead` always exists"
      },
      filters: %Schema{
        type: :object,
        additionalProperties: %Schema{
          oneOf: [%Schema{type: :string}, %Schema{type: :integer}, %Schema{type: :boolean}]
        },
        description: "Equality filters the resource declares, validated against every target"
      }
    }
  })
end
