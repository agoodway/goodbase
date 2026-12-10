defmodule GoodBase.Support.MCP.AdminServer do
  @moduledoc """
  Ready-to-use admin MCP server exposing `GoodBase.Support.MCP.AdminTools`
  alongside the core `goodbase` admin tools (`DebugLog`, `Workflows`,
  `Settings`, `FeatureFlags`, `Users`, and admin `whoami`).

  Enable it in `config/user_app.exs`:

      config :goodbase, GoodBase.MCP, admin_server: GoodBase.Support.MCP.AdminServer

  When you combine multiple optional apps (such as `goodbase_support`,
  `goodbase_issues`, and `goodbase_analytics`) or add user-app admin tools,
  define your own server with `use GoodBase.MCP.Server, admin: true` and list
  each component module in `components:`.
  """

  use GoodBase.MCP.Server,
    admin: true,
    name: "goodbase-admin",
    version: "0.1.0",
    instructions:
      "Installation-wide superadmin tools for support tickets and live chats, debug logs, workflows, app settings, feature flags, and users.",
    components: [
      GoodBase.MCP.AdminTools.DebugLog,
      GoodBase.MCP.AdminTools.Workflows,
      GoodBase.MCP.AdminTools.Settings,
      GoodBase.MCP.AdminTools.FeatureFlags,
      GoodBase.MCP.AdminTools.Users,
      GoodBase.Support.MCP.AdminTools
    ]
end
