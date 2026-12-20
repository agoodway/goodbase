defmodule GoodBase.Analytics.MCP.AdminServer do
  @moduledoc """
  Ready-to-use admin MCP server exposing `GoodBase.Analytics.MCP.AdminTools`
  alongside the core `goodbase` admin tools (`AccountProfiles`, `DebugLog`,
  `Workflows`, `Settings`, `FeatureFlags`, `Users`, and admin `whoami`).

  Enable it in `config/user_app.exs`:

      config :goodbase, GoodBase.MCP, admin_server: GoodBase.Analytics.MCP.AdminServer

  When you combine multiple optional apps (such as `goodbase_analytics`,
  `goodbase_issues`, and `goodbase_support`) or add user-app admin tools,
  define your own server with `use GoodBase.MCP.Server, admin: true,
  default_tools: true` and list each optional component module in `components:`.
  """

  use GoodBase.MCP.Server,
    admin: true,
    default_tools: true,
    name: "goodbase-admin",
    version: "0.1.0",
    instructions:
      "Installation-wide superadmin tools for analytics, account profiles, debug logs, workflows, app settings, feature flags, and users.",
    components: [GoodBase.Analytics.MCP.AdminTools]
end
