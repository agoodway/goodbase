defmodule GoodBase.Issues.MCP.AdminServer do
  @moduledoc """
  Ready-to-use admin MCP server exposing `GoodBase.Issues.MCP.AdminTools`
  alongside the core `goodbase` admin tools (`AccountProfiles`, `DebugLog`,
  `Workflows`, `Settings`, `FeatureFlags`, `Users`, and admin `whoami`).

  Enable it in `config/user_app.exs`:

      config :goodbase, GoodBase.MCP, admin_server: GoodBase.Issues.MCP.AdminServer

  When you combine multiple optional apps (such as `goodbase_issues`,
  `goodbase_support`, and `goodbase_analytics`) or add user-app admin tools,
  define your own server with `use GoodBase.MCP.Server, admin: true,
  default_tools: true` and list each optional component module in `components:`.
  """

  use GoodBase.MCP.Server,
    admin: true,
    default_tools: true,
    name: "goodbase-admin",
    version: "0.1.0",
    instructions:
      "Installation-wide superadmin tools for errors, account profiles, debug logs, workflows, app settings, feature flags, and users.",
    components: [GoodBase.Issues.MCP.AdminTools]
end
