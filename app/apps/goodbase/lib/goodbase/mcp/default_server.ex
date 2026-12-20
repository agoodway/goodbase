defmodule GoodBase.MCP.DefaultServer do
  @moduledoc """
  The MCP server used when no `server:` is configured for `GoodBase.MCP`. It
  exposes only the core tools.
  """

  use GoodBase.MCP.Server,
    name: "goodbase",
    components: [GoodBase.MCP.Tools.AccountProfiles],
    version: "0.1.0",
    instructions: "Call whoami to see which user and account this connection acts for."
end
