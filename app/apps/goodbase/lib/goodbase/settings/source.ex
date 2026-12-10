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

  @doc "Optional short description shown below the group heading on `/admin/settings`."
  @callback description() :: String.t()

  @doc "The settings this source declares, in display order."
  @callback settings() :: [Setting.t()]

  @optional_callbacks description: 0
end
