defmodule GoodBase.Support.Permissions do
  @moduledoc """
  Account-level permissions for `apps/goodbase_support`. List this module under
  `config :goodbase, GoodBase.Authorization, features: [...]` to enable account
  support screens and ticket access.
  """
  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"support\"`."
  @spec key() :: String.t()
  def key, do: "support"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Support"

  @impl true
  @doc "Returns the support permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "support:view",
        description: "View your own support chats and tickets in this account",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "support:create",
        description: "Start support chats, reply, and create support tickets",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "support:paid_reply",
        description: "Sponsor a metered bot reply for a granted support session",
        default_roles: []
      },
      %Permission{
        name: "support:manage",
        description: "View and reply to all support tickets and chats for this account",
        default_roles: [:admin]
      }
    ]
  end
end
