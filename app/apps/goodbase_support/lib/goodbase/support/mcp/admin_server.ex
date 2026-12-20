defmodule GoodBase.Support.MCP.AdminServer do
  @moduledoc """
  Ready-to-use admin MCP server exposing `GoodBase.Support.MCP.AdminTools`
  alongside the default `goodbase` admin tools (`AccountProfiles`, `DebugLog`,
  `Workflows`, `Settings`, `FeatureFlags`, `Users`, and admin `whoami`).

  Enable it in `config/user_app.exs`:

      config :goodbase, GoodBase.MCP, admin_server: GoodBase.Support.MCP.AdminServer

  When you combine multiple optional apps (such as `goodbase_support`,
  `goodbase_issues`, and `goodbase_analytics`) or add user-app admin tools,
  define your own server with
  `use GoodBase.MCP.Server, admin: true, default_tools: true` and list each
  component module in `components:`.
  """

  use GoodBase.MCP.Server,
    admin: true,
    name: "goodbase-admin",
    version: "0.1.0",
    instructions:
      "Installation-wide superadmin tools for support tickets and live chats, account profiles, debug logs, workflows, app settings, feature flags, and users.",
    default_tools: true,
    components: [GoodBase.Support.MCP.AdminTools]
end
