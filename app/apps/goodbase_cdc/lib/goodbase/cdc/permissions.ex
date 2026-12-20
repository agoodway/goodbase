defmodule GoodBase.CDC.Permissions do
  @moduledoc "Opt-in account permissions. Stream management always requires installation authority."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission
  @impl true
  def key, do: "cdc"
  @impl true
  def name, do: "Change capture"
  @impl true
  def permissions do
    for {key, description} <- [
          {"view", "Inspect failed changes"},
          {"replay", "Retry failed changes"},
          {"manage", "Manage streams as installation administrator"}
        ] do
      %Permission{name: "cdc:" <> key, description: description, default_roles: []}
    end
  end
end
