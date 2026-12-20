defmodule GoodBase.Authorization.Features.Roles do
  @moduledoc "Permissions for managing the roles of an account."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"roles\"`."
  @spec key() :: String.t()
  def key, do: "roles"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Roles"

  @impl true
  @doc "Returns the role permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "roles:view",
        description: "See the account's roles",
        default_roles: [:admin]
      },
      %Permission{
        name: "roles:manage",
        description: "Create, edit and delete roles",
        default_roles: [:admin]
      }
    ]
  end
end
