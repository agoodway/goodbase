defmodule GoodBase.MCP.DefaultAdminServer do
  @moduledoc """
  Ready-to-use admin MCP server for `/admin/mcp` exposing the core admin
  `whoami` tool and the optional `goodbase` admin components:

    * `GoodBase.MCP.AdminTools.DebugLog`
    * `GoodBase.MCP.AdminTools.Workflows`
    * `GoodBase.MCP.AdminTools.Settings`
    * `GoodBase.MCP.AdminTools.FeatureFlags`
    * `GoodBase.MCP.AdminTools.Users`

  Enable it in `config/user_app.exs`:

      config :goodbase, GoodBase.MCP, admin_server: GoodBase.MCP.DefaultAdminServer

  To add your own superadmin tools or optional-app tools (such as
  `GoodBase.Issues.MCP.AdminTools`), define an admin server module with
  `use GoodBase.MCP.Server, admin: true, components: [...]`.
  """

  use GoodBase.MCP.Server,
    admin: true,
    name: "goodbase-admin",
    version: "0.1.0",
    instructions:
      "Installation-wide superadmin tools. Call whoami to check the connected superadmin, or inspect debug logs, pgflow workflows, app settings, feature flags, and users.",
    components: [
      GoodBase.MCP.AdminTools.DebugLog,
      GoodBase.MCP.AdminTools.Workflows,
      GoodBase.MCP.AdminTools.Settings,
      GoodBase.MCP.AdminTools.FeatureFlags,
      GoodBase.MCP.AdminTools.Users
    ]
end
