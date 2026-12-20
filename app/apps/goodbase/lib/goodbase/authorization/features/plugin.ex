defmodule GoodBase.Authorization.Features.Plugin do
  @moduledoc "Installed operation permissions, independent of account activation."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission
  alias GoodBase.Plugins
  @impl true
  def key, do: "plugin"
  @impl true
  def name, do: "Plugin operations"
  @impl true
  def permissions do
    for {_, surface} <- Enum.sort(Plugins.surfaces()),
        {name, description} <- Enum.sort(surface.permissions) do
      %Permission{name: name, description: description, default_roles: []}
    end
  end
end
