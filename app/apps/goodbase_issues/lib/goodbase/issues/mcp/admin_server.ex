defmodule GoodBase.Issues.MCP.AdminServer do
  @moduledoc """
  Ready-to-use admin MCP server exposing `GoodBase.Issues.MCP.AdminTools`
  alongside the core `goodbase` admin tools (`DebugLog`, `Workflows`,
  `Settings`, `FeatureFlags`, `Users`, and admin `whoami`).

  Enable it in `config/user_app.exs`:

      config :goodbase, GoodBase.MCP, admin_server: GoodBase.Issues.MCP.AdminServer

  When you also have user-app admin tools, define your own server with
  `use GoodBase.MCP.Server, admin: true` and list
  `GoodBase.Issues.MCP.AdminTools` in its `components:`.
  """

  use GoodBase.MCP.Server,
    admin: true,
    name: "goodbase-admin",
    version: "0.1.0",
    instructions:
      "Installation-wide superadmin tools for errors, debug logs, workflows, app settings, feature flags, and users.",
    components: [
      GoodBase.MCP.AdminTools.DebugLog,
      GoodBase.MCP.AdminTools.Workflows,
      GoodBase.MCP.AdminTools.Settings,
      GoodBase.MCP.AdminTools.FeatureFlags,
      GoodBase.MCP.AdminTools.Users,
      GoodBase.Issues.MCP.AdminTools
    ]
end
