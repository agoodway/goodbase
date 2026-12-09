defmodule GoodBase.Routines.MCP.Server do
  @moduledoc """
  An MCP server exposing only the routines tools (and `whoami`). Serve it with
  `config :goodbase, GoodBase.MCP, server: GoodBase.Routines.MCP.Server`, or
  add the three tool components to your own `GoodBase.MCP.Server`.
  """

  use GoodBase.MCP.Server,
    name: "goodbase-routines",
    version: "0.1.0",
    instructions:
      "Call list_flows, list_actions or list_agents first. start_flow returns a run_id at once; poll get_run for the result.",
    components: [
      GoodBase.Routines.MCP.FlowTools,
      GoodBase.Routines.MCP.ActionTools,
      GoodBase.Routines.MCP.AgentTools
    ]
end
