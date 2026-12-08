defmodule GoodBase.Authorization.Features.Mcp do
  @moduledoc "Permissions for connecting AI clients to an account over MCP."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"mcp\"`."
  @spec key() :: String.t()
  def key, do: "mcp"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "MCP"

  @impl true
  @doc "Returns the MCP permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "mcp:connect",
        description: "Connect AI clients to this account over MCP",
        default_roles: [:admin, :member]
      }
    ]
  end
end
