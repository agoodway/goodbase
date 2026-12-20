defmodule GoodBase.SearchWeb.Schemas.SimilarRequest do
  @moduledoc "Supply exactly one of q and source_id."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SimilarRequest",
    type: :object,
    additionalProperties: false,
    required: [:resource],
    properties: %{
      q: %Schema{type: :string, description: "At most 8000 Unicode scalars after trimming"},
      source_id: %Schema{type: :string},
      resource: %Schema{type: :string},
      strategy: %Schema{type: :string, enum: ~w(keyword auto hybrid semantic), default: "keyword"},
      filters: %Schema{type: :object, additionalProperties: true},
      limit: %Schema{type: :integer, minimum: 1, maximum: 25, default: 5}
    }
  })
end
