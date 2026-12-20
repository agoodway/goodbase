defmodule GoodBaseWeb.Schemas.ServiceAccountUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/service-accounts/{id}`.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountUpdateRequest",
    type: :object,
    required: [:lock_version, :reason],
    properties: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 100},
      purpose: %Schema{type: :string, minLength: 1, maxLength: 500},
      daily_usd_cents: %Schema{
        type: :integer,
        minimum: 0,
        nullable: true,
        description: "Daily spending cap in US cents; null removes it. Needs `spending:manage`."
      },
      lock_version: %Schema{
        type: :integer,
        minimum: 1,
        description: "The `lock_version` you last read. A newer one answers 409."
      },
      reason: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 200,
        description: "Why you are making this change. Kept in the history."
      }
    }
  })
end
