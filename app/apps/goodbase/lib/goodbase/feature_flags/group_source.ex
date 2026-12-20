defmodule GoodBase.FeatureFlags.GroupSource do
  @moduledoc """
  Behaviour for modules that register feature flag targeting groups.

  Optional upstream apps register sources under
  `config :goodbase, :extra_feature_flag_group_sources, key: MyModule`; user
  apps register sources under
  `config :goodbase, GoodBase.FeatureFlags, group_sources: [MyModule]`.
  """

  alias GoodBase.FeatureFlags.Group

  @doc "Returns the list of `GoodBase.FeatureFlags.Group` definitions from this source."
  @callback groups() :: [Group.t()]
end
