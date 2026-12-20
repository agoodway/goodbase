defmodule GoodBaseWeb.Schemas.ServiceAccount do
  @moduledoc """
  A workload identity of one account.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccount",
    type: :object,
    required: [
      :id,
      :name,
      :purpose,
      :status,
      :reason,
      :daily_usd_cents,
      :assigned_permissions,
      :effective_permissions,
      :external_effective_permissions,
      :lock_version,
      :creator_id,
      :inserted_at,
      :updated_at
    ],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      name: %Schema{type: :string},
      purpose: %Schema{type: :string},
      status: %Schema{
        type: :string,
        enum: ["active", "suspended", "revoked"],
        description: "A suspended service account can resume; a revoked one cannot"
      },
      reason: %Schema{type: :string, description: "The reason given for the last change"},
      daily_usd_cents: %Schema{
        type: :integer,
        nullable: true,
        description: "Daily spending cap in US cents; null for no cap of its own"
      },
      assigned_permissions: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "Every permission given to the service account"
      },
      effective_permissions: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "Those that background work inside the installation may use now"
      },
      external_effective_permissions: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "Those that its own credentials, such as API keys, may use now"
      },
      lock_version: %Schema{
        type: :integer,
        minimum: 1,
        description: "Send it back with your next change"
      },
      creator_id: %Schema{type: :string, format: :uuid, nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
