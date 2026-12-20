defmodule GoodBase.Authorization.Features.Members do
  @moduledoc "Permissions for managing the users of an account."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"members\"`."
  @spec key() :: String.t()
  def key, do: "members"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Members"

  @impl true
  @doc "Returns the member permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "members:view",
        description: "See the account's users and their roles",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "members:invite",
        description: "Add users to the account",
        default_roles: [:admin]
      },
      %Permission{
        name: "members:remove",
        description: "Remove users from the account",
        default_roles: [:admin]
      },
      %Permission{
        name: "members:lock",
        description: "Lock and unlock users’ access to the account",
        default_roles: []
      },
      %Permission{
        name: "members:assign_roles",
        description: "Change which roles a user holds",
        default_roles: [:admin]
      },
      %Permission{
        name: "members:impersonate",
        description: "Act as another user of the account",
        default_roles: [:admin]
      }
    ]
  end
end
