defmodule GoodBase.Authorization.Features.Hooks do
  @moduledoc "Account rule management."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission
  @impl true
  def key, do: "hooks"
  @impl true
  def name, do: "Hooks"
  @impl true
  def permissions do
    [
      %Permission{
        name: "hooks:manage_rules",
        description: "Manage account hook rules",
        default_roles: []
      }
    ]
  end
end
