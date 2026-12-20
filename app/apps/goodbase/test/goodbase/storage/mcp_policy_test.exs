defmodule GoodBase.Storage.MCPPolicyTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.Policy
  alias GoodBase.Storage.MCP.{FileTools, Server}

  test "Policy.build/1 accepts GoodBase.Storage.MCP.Server with all file tool rules" do
    assert {:ok, rules} = Policy.build(Server)

    assert rules == %{
             "whoami" => %Rule{scope: "mcp:read", permission: nil, service_account: true},
             "list_file_uploaders" => %Rule{scope: "mcp:read", permission: "files:view"},
             "list_files" => %Rule{scope: "mcp:read", permission: "files:view"},
             "get_file" => %Rule{scope: "mcp:read", permission: "files:view"},
             "get_file_url" => %Rule{scope: "mcp:read", permission: "files:view"},
             "upload_file" => %Rule{scope: "mcp:write", permission: "files:upload"},
             "presign_file_upload" => %Rule{scope: "mcp:write", permission: "files:upload"},
             "confirm_file_upload" => %Rule{scope: "mcp:write", permission: "files:upload"},
             "delete_file" => %Rule{scope: "mcp:write", permission: "files:delete"}
           }
  end

  test "FileTools declares eight access rules matching its tools" do
    assert length(FileTools.__mcp_access__()) == 8
  end
end
