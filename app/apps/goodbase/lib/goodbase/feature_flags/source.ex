defmodule GoodBase.FeatureFlags.Source do
  @moduledoc """
  Behaviour for modules that declare feature flags in code.

  Optional upstream apps register sources under
  `config :goodbase, :extra_feature_flag_sources, key: MySource`; user apps
  register sources under
  `config :goodbase, GoodBase.FeatureFlags, sources: [MySource]`.
  """

  alias GoodBase.FeatureFlags.Definition

  @doc ~s/A short unique identifier for this source (e.g. `"support"`, `"billing"`)./
  @callback key() :: String.t()

  @doc "A human-readable label for this source shown in the admin UI."
  @callback name() :: String.t()

  @doc "Returns the `GoodBase.FeatureFlags.Definition` structs declared by this source."
  @callback flags() :: [Definition.t()]
end
