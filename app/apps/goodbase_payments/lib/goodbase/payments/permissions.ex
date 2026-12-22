defmodule GoodBase.Payments.Permissions do
  @moduledoc """
  Account-level permissions for `apps/goodbase_payments`.

  - `billing:view` defaults to Owner and Admin (`default_roles: [:admin]`,
    since Owners automatically hold every permission).
  - `billing:manage` defaults to Owner only (`default_roles: []`).
  """
  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"billing\"`."
  @spec key() :: String.t()
  def key, do: "billing"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Billing"

  @impl true
  @doc "Returns the billing permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "billing:view",
        description:
          "View subscription status, plan details, and invoice history for this account",
        default_roles: [:admin]
      },
      %Permission{
        name: "billing:manage",
        description:
          "Start checkout, open the billing portal, and change payment methods or plans",
        default_roles: []
      }
    ]
  end
end
