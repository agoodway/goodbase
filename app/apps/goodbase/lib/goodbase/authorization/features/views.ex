defmodule GoodBase.Authorization.Features.Views do
  @moduledoc "Permissions for the saved views of list pages (`GoodBase.Views`)."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"views\"`."
  @spec key() :: String.t()
  def key, do: "views"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Views"

  @impl true
  @doc "Returns the view permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "views:manage",
        description: "Create, change and delete views shared with the account",
        default_roles: [:admin]
      }
    ]
  end
end
