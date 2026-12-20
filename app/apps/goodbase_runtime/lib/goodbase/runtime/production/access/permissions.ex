defmodule GoodBase.Runtime.Production.Access.Permissions do
  @moduledoc "Account permissions for the independently gated production read profile."
  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  def key, do: "runtime"

  @impl true
  def name, do: "Runtime"

  @impl true
  def permissions do
    [
      %Permission{name: "runtime:inspect", description: "Inspect recent production observations"},
      %Permission{name: "runtime:incidents", description: "Read captured production incidents"}
    ]
  end
end
