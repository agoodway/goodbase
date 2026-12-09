defmodule GoodBase.Routines.Permissions do
  @moduledoc """
  Permissions for the routines MCP tools. List this module under
  `config :goodbase, GoodBase.Authorization, features: [...]` to serve them.
  """

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\\\"routines\\\"`."
  @spec key() :: String.t()
  def key, do: "routines"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Routines"

  @impl true
  @doc "Returns the routines permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "routines:view",
        description: "See this account's workflows, actions, agents and runs",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "routines:run",
        description: "Start workflows, run actions and message agents",
        default_roles: [:admin]
      }
    ]
  end
end
