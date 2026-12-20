defmodule GoodBaseWeb.Schemas.ServiceAccountStatusRequest do
  @moduledoc """
  The body that suspends, resumes or revokes a service account.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountStatusRequest",
    type: :object,
    required: [:lock_version, :reason],
    properties: %{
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
