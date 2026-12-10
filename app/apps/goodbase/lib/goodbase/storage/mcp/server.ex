defmodule GoodBase.Storage.MCP.Server do
  @moduledoc """
  An MCP server exposing only the file storage tools (and `whoami`). Serve it
  with `config :goodbase, GoodBase.MCP, server: GoodBase.Storage.MCP.Server`,
  or add `GoodBase.Storage.MCP.FileTools` to your own `GoodBase.MCP.Server`.
  """

  use GoodBase.MCP.Server,
    name: "goodbase-storage",
    version: "0.1.0",
    instructions:
      "Call list_file_uploaders to see available uploaders and size limits. Use upload_file for small base64 payloads, or presign_file_upload followed by confirm_file_upload for direct cloud uploads.",
    components: [
      GoodBase.Storage.MCP.FileTools
    ]
end
