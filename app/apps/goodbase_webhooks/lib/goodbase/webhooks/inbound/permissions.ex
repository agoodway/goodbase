defmodule GoodBase.Webhooks.Inbound.Permissions do
  @moduledoc """
  Permissions for account-scoped inbound webhooks. List this module under
  `config :goodbase, GoodBase.Authorization, features: [...]` to turn them on.

  Registered separately from `GoodBase.Webhooks.Permissions` so outbound
  webhook grants do not grant access to inbound payloads, secrets, or replay.
  Both default to Owner and Admin only; Member receives neither by default.
  """

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc ~s(Returns `"inbound_webhooks"`.)
  @spec key() :: String.t()
  def key, do: "inbound_webhooks"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Inbound webhooks"

  @impl true
  @doc "Returns the account-scoped inbound webhook permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "inbound_webhooks:view",
        description:
          "List inbound handlers and endpoints; inspect events, payloads, and attempts",
        default_roles: [:admin]
      },
      %Permission{
        name: "inbound_webhooks:manage",
        description:
          "Create, update, disable, or delete inbound endpoints; reveal or rotate secrets; replay events",
        default_roles: [:admin]
      }
    ]
  end
end
