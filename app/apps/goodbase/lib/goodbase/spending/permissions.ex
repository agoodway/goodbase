defmodule GoodBase.Spending.Permissions do
  @moduledoc "Account-level spending controls and summaries."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission
  @impl true
  def key, do: "spending"
  @impl true
  def name, do: "Spending"
  @impl true
  def permissions do
    [
      %Permission{
        name: "spending:view",
        description: "View account spending totals and receipts"
      },
      %Permission{name: "spending:manage", description: "Tighten or pause account spending"}
    ]
  end
end
