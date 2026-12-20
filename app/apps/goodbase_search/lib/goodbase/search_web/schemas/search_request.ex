defmodule GoodBase.SearchWeb.Schemas.SearchRequest do
  @moduledoc "Omit `resource` and `resources` to search every eligible target for the selected mode."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SearchRequest",
    type: :object,
    additionalProperties: false,
    properties: %{
      q: %Schema{type: :string, description: "Trimmed; at most `limits.term_max` characters"},
      resource: %Schema{
        type: :string,
        description: "One resource; mutually exclusive with `resources`"
      },
      resources: %Schema{type: :array, items: %Schema{type: :string}, minItems: 1},
      limit: %Schema{
        type: :integer,
        minimum: 1,
        description: "Across the whole response; default `limits.search_default`"
      },
      per_group: %Schema{type: :integer, minimum: 1},
      min_chars: %Schema{type: :integer, minimum: 1},
      highlight: %Schema{type: :boolean},
      mode: %Schema{
        type: :string,
        enum: ["direct", "indexed"],
        description:
          "Defaults to `direct`. `indexed` returns one ranked list without group options or min_chars."
      },
      group_by: %Schema{type: :string, enum: ["resource"]},
      group: %Schema{type: :string, description: "The group to continue, with `after`"},
      after: %Schema{
        type: :string,
        description: "A `next_after` or `retry_after` from the same request"
      },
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
