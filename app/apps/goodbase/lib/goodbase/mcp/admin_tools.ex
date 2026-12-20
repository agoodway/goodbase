defmodule GoodBase.MCP.AdminTools do
  @moduledoc """
  The core admin tool components every admin MCP server normally carries.

  Pass `default_tools: true` with `admin: true` to `use GoodBase.MCP.Server`
  to mount them in this order, ahead of the server's own `components:`.
  """

  @components [
    GoodBase.MCP.AdminTools.AccountProfiles,
    GoodBase.MCP.AdminTools.DebugLog,
    GoodBase.MCP.AdminTools.Workflows,
    GoodBase.MCP.AdminTools.Settings,
    GoodBase.MCP.AdminTools.FeatureFlags,
    GoodBase.MCP.AdminTools.Users
  ]

  @doc "The default admin tool component modules, in mount order."
  @spec components() :: [module()]
  def components, do: @components
end
