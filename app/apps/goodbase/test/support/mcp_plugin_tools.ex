defmodule GoodBase.MCPPluginTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  access "loyalty_balance", scope: :read, permission: "plugin:acme.loyalty:view"

  plugin_tool("loyalty_balance", "View points",
    plugin: "acme.loyalty",
    operation: "balance",
    version: 1,
    kind: :read,
    input: %{},
    output: %{"points" => "integer"}
  )

  access "loyalty_adjust", scope: :write, permission: "plugin:acme.loyalty:adjust"

  plugin_tool("loyalty_adjust", "Adjust points",
    plugin: "acme.loyalty",
    operation: "adjust",
    version: 1,
    kind: :write,
    input: %{"points" => "integer"},
    output: %{"points" => "integer"}
  )
end
