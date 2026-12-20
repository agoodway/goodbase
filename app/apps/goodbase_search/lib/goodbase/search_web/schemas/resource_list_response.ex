defmodule GoodBase.SearchWeb.Schemas.ResourceListResponse do
  @moduledoc "Resources the caller may use, and the limits that bound every request."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ResourceListResponse",
    type: :object,
    required: [:data, :limits],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          title: "SearchResource",
          type: :object,
          required: [:name, :label, :operations, :filters, :metadata],
          properties: %{
            name: %Schema{type: :string},
            label: %Schema{type: :string},
            operations: %Schema{
              type: :array,
              items: %Schema{
                type: :string,
                enum: ["search", "suggest", "resolve", "retrieve", "similar"]
              }
            },
            filters: %Schema{
              type: :object,
              additionalProperties: %Schema{
                type: :object,
                required: [:type, :values, :operators],
                properties: %{
                  type: %Schema{
                    type: :string,
                    enum: ["enum", "string", "uuid", "date", "boolean", "integer"]
                  },
                  values: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
                  operators: %Schema{type: :array, items: %Schema{type: :string, enum: ["eq"]}}
                }
              }
            },
            metadata: %Schema{
              type: :object,
              additionalProperties: %Schema{
                type: :object,
                required: [:type, :nullable],
                properties: %{
                  type: %Schema{type: :string, enum: ["string", "number", "integer", "boolean"]},
                  nullable: %Schema{type: :boolean}
                }
              }
            }
          }
        }
      },
      limits: %Schema{
        type: :object,
        required: [
          :suggest_default,
          :suggest_max,
          :search_default,
          :search_max,
          :resolve_max,
          :term_max
        ],
        properties: %{
          suggest_default: %Schema{type: :integer},
          suggest_max: %Schema{type: :integer},
          search_default: %Schema{type: :integer},
          search_max: %Schema{type: :integer},
          resolve_max: %Schema{type: :integer},
          term_max: %Schema{type: :integer}
        }
      }
    }
  })
end
