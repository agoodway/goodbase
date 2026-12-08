defmodule GoodBase.Authorization.Feature do
  @moduledoc """
  Behaviour for a group of related permissions.

  A feature's permission names must start with `"<key>:"`. Features are listed
  in `config :goodbase, GoodBase.Authorization, features: [...]`.
  """

  alias GoodBase.Authorization.Permission

  @doc "Short identifier used as the prefix of every permission name, e.g. `\"members\"`."
  @callback key() :: String.t()

  @doc "Human-readable group heading."
  @callback name() :: String.t()

  @doc "The permissions this feature declares."
  @callback permissions() :: [Permission.t()]
end
