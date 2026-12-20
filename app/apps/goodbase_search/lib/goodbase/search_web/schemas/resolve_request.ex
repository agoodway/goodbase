defmodule GoodBase.SearchWeb.Schemas.ResolveRequest do
  @moduledoc "Selected IDs to confirm under the picker's profile and filters."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ResolveRequest",
    type: :object,
    additionalProperties: false,
    required: [:resource, :ids],
    properties: %{
      resource: %Schema{type: :string},
      ids: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "At most `limits.resolve_max` IDs"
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
