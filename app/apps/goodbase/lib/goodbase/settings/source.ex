defmodule GoodBase.Settings.Source do
  @moduledoc """
  Behaviour for a group of related settings.

  A source's setting keys must start with `"<key>:"`. A user app lists its
  sources in `config :goodbase, GoodBase.Settings, sources: [...]`.
  """

  alias GoodBase.Settings.Setting

  @doc "Short identifier used as the prefix of every setting key, e.g. `\"brand\"`."
  @callback key() :: String.t()

  @doc "Human-readable group name on the admin screen."
  @callback name() :: String.t()

  @doc "The settings this source declares, in display order."
  @callback settings() :: [Setting.t()]
end
