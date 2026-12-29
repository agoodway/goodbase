defmodule GoodBaseWeb.Schemas.AdminUserResponse do
  @moduledoc """
  The response of `GET /api/v1/admin/users/{id_or_email}`.
  """
  alias GoodBaseWeb.Schemas.AdminUser
  alias OpenApiSpex.Schema

  require OpenApiSpex

  @role %Schema{
    type: :object,
    required: [:id, :name, :template_key],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      name: %Schema{type: :string},
      template_key: %Schema{type: :string, nullable: true}
    }
  }

  @membership %Schema{
    type: :object,
    required: [:account_id, :account_name, :account_slug, :account_status, :joined_at, :roles],
    properties: %{
      account_id: %Schema{type: :string, format: :uuid},
      account_name: %Schema{type: :string},
      account_slug: %Schema{type: :string},
      account_status: %Schema{type: :string},
      joined_at: %Schema{type: :string, format: :"date-time"},
      roles: %Schema{type: :array, items: @role}
    }
  }

  @properties Map.put(AdminUser.properties(), :memberships, %Schema{
                type: :array,
                items: @membership
              })

  OpenApiSpex.schema(%{
    title: "AdminUserResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: Enum.sort(Map.keys(@properties)),
        properties: @properties
      }
    }
  })
end
