defmodule GoodBase.Authorization.Features.Plugins do
  @moduledoc "Account plugin inventory and configuration."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission
  @impl true
  def key, do: "plugins"
  @impl true
  def name, do: "Plugins"
  @impl true
  def permissions do
    [
      %Permission{name: "plugins:view", description: "View account plugins", default_roles: []},
      %Permission{
        name: "plugins:manage",
        description: "Manage account plugins",
        default_roles: []
      }
    ]
  end
end
