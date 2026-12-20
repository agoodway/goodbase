defmodule GoodBase.SearchWeb.Schemas.RetrievalResponse do
  @moduledoc "Cited passages or related document references, with actual execution details."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "RetrievalResponse",
    type: :object,
    required: [:data, :strategy, :warnings, :partial, :coverage],
    properties: %{
      data: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:id, :resource, :source_id, :version, :title, :path],
          properties: %{
            id: %Schema{type: :string},
            resource: %Schema{type: :string},
            source_id: %Schema{type: :string},
            version: %Schema{type: :integer},
            title: %Schema{type: :string, nullable: true},
            path: %Schema{type: :string, nullable: true},
            section: %Schema{type: :string, nullable: true},
            position: %Schema{type: :integer},
            start: %Schema{type: :integer, nullable: true},
            end: %Schema{type: :integer, nullable: true},
            content: %Schema{type: :string},
            citation: %Schema{type: :integer},
            score: %Schema{type: :number}
          }
        }
      },
      strategy: %Schema{type: :string, enum: ~w(keyword hybrid semantic)},
      format: %Schema{type: :string, enum: ~w(text markdown structured)},
      warnings: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          required: [:reason],
          properties: %{reason: %Schema{type: :string}}
        }
      },
      coverage: %Schema{
        type: :object,
        nullable: true,
        properties: %{embedded: %Schema{type: :integer}, total: %Schema{type: :integer}}
      },
      partial: %Schema{type: :boolean},
      context: %Schema{type: :string},
      token_count: %Schema{type: :integer},
      token_count_estimated: %Schema{type: :boolean},
      omitted_count: %Schema{type: :integer},
      omission_reason: %Schema{type: :string, nullable: true}
    }
  })
end
