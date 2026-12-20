defmodule GoodBase.SearchWeb.Schemas.RetrievalRequest do
  @moduledoc "Explicit retrieval. Estimates are not hard token limits."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "RetrievalRequest",
    type: :object,
    additionalProperties: false,
    required: [:q],
    properties: %{
      q: %Schema{type: :string, description: "At most 8000 Unicode scalars after trimming"},
      resource: %Schema{type: :string},
      resources: %Schema{type: :array, minItems: 1, items: %Schema{type: :string}},
      strategy: %Schema{type: :string, enum: ~w(keyword auto hybrid semantic), default: "keyword"},
      filters: %Schema{type: :object, additionalProperties: true},
      limit: %Schema{type: :integer, minimum: 1, maximum: 30, default: 8},
      max_per_document: %Schema{type: :integer, minimum: 1, maximum: 30},
      surrounding_chunks: %Schema{type: :integer, minimum: 0, maximum: 30},
      format: %Schema{type: :string, enum: ~w(text markdown structured)},
      count_mode: %Schema{type: :string, enum: ~w(exact estimated), default: "exact"},
      max_tokens: %Schema{type: :integer, minimum: 1, maximum: 16_000, default: 4000}
    }
  })
end
