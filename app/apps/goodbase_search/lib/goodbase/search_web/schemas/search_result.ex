defmodule GoodBase.SearchWeb.Schemas.SearchResult do
  @moduledoc "One hit: a string ID, approved presentation data and UTF-16 highlight ranges."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SearchResult",
    type: :object,
    required: [:resource, :id, :title, :metadata, :highlights],
    properties: %{
      resource: %Schema{type: :string},
      id: %Schema{type: :string},
      title: %Schema{type: :string, nullable: true},
      subtitle: %Schema{type: :string, nullable: true},
      description: %Schema{type: :string, nullable: true},
      icon: %Schema{type: :string, nullable: true},
      image: %Schema{type: :string, nullable: true},
      badge: %Schema{type: :string, nullable: true},
      path: %Schema{type: :string, nullable: true},
      metadata: %Schema{
        type: :object,
        additionalProperties: true,
        description: "Only metadata the resource exposes to the API"
      },
      highlights: %Schema{
        type: :object,
        description: "Half-open UTF-16 code unit ranges per presented field",
        additionalProperties: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            required: [:start, :end],
            properties: %{start: %Schema{type: :integer}, end: %Schema{type: :integer}}
          }
        }
      }
    }
  })
end
