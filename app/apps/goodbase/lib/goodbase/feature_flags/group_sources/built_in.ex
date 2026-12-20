defmodule GoodBase.FeatureFlags.GroupSources.BuiltIn do
  @moduledoc """
  Built-in upstream feature flag groups evaluated purely from `GoodBase.Accounts.Scope`.
  """

  @behaviour GoodBase.FeatureFlags.GroupSource

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.FeatureFlags.Group

  @impl true
  def groups do
    [
      %Group{
        key: "superadmins",
        label: "Superadmins",
        description: "Non-impersonating installation superadmins.",
        match: &Scope.superadmin?/1
      },
      %Group{
        key: "account_owners",
        label: "Account owners",
        description: "Members holding an owner role on the active account.",
        match: &match?(%Scope{owner?: true}, &1)
      },
      %Group{
        key: "active_accounts",
        label: "Active accounts",
        description: "Callers acting in an active (non-suspended) account.",
        match: &match?(%Scope{account: %Account{status: :active}}, &1)
      },
      %Group{
        key: "suspended_accounts",
        label: "Suspended accounts",
        description: "Callers acting in a suspended account.",
        match: &match?(%Scope{account: %Account{status: :suspended}}, &1)
      }
    ]
  end
end
