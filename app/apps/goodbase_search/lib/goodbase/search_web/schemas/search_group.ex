defmodule GoodBase.SearchWeb.Schemas.SearchGroup do
  @moduledoc "One resource in a grouped page: a continuation, or a retry position after a failure."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SearchGroup",
    type: :object,
    required: [:resource, :label, :status],
    properties: %{
      resource: %Schema{type: :string},
      label: %Schema{type: :string},
      status: %Schema{type: :string, enum: ["ok", "failed"]},
      next_after: %Schema{
        type: :string,
        nullable: true,
        description: "Present when `ok`; null once the group is exhausted"
      },
      reason: %Schema{type: :string, enum: ["timeout", "resource_failed"]},
      retry_after: %Schema{
        type: :string,
        description: "Present when `failed`; resumes this group"
      }
    }
  })
end
