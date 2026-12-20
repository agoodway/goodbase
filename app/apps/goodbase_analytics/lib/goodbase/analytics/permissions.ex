defmodule GoodBase.Analytics.Permissions do
  @moduledoc """
  Permissions for an account's analytics report, listed under
  `config :goodbase, GoodBase.Authorization, features:`.
  """

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\\\"analytics\\\"`."
  @spec key() :: String.t()
  def key, do: "analytics"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Analytics"

  @impl true
  @doc "Returns the analytics permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "analytics:view",
        description: "See this account's analytics: visits, pages and events of its members",
        default_roles: [:admin]
      }
    ]
  end
end
