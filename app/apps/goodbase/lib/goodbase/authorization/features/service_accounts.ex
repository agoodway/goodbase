defmodule GoodBase.Authorization.Features.ServiceAccounts do
  @moduledoc "Human permissions for managing internal workload identities."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission

  @impl true
  def key, do: "service_accounts"
  @impl true
  def name, do: "Service accounts"
  @impl true
  def permissions do
    [
      %Permission{name: "service_accounts:view", description: "Inspect service accounts"},
      %Permission{
        name: "service_accounts:manage",
        description: "Manage service account lifecycle"
      },
      %Permission{
        name: "service_accounts:delegate",
        description: "Delegate permissions to service accounts"
      }
    ]
  end
end
