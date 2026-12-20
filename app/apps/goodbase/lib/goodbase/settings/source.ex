defmodule GoodBase.Settings.Source do
  @moduledoc """
  Behaviour for a group of related settings.

  A source's setting keys must start with `"<key>:"`. A user app lists its
  sources in `config :goodbase, GoodBase.Settings, sources: [...]`.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Settings
  alias GoodBase.Settings.Setting

  @doc "Short identifier used as the prefix of every setting key, e.g. `\"brand\"`."
  @callback key() :: String.t()

  @doc "Human-readable group name on the admin screen."
  @callback name() :: String.t()

  @doc "Optional short description shown below the group heading on `/admin/settings`."
  @callback description() :: String.t()

  @doc "The settings this source declares, in display order."
  @callback settings() :: [Setting.t()]

  @doc """
  Optional cross-setting validator called before overrides for this source are
  persisted or reset.

  Receives a map of every setting key in this source to its proposed effective
  value and the acting `scope`. Return `:ok` to allow the write or
  `{:error, message}` to refuse it.
  """
  @callback validate(%{String.t() => Settings.value()}, Scope.t()) :: :ok | {:error, String.t()}

  @doc "Optional function component receiving the source panel as :source."
  @callback header_action_component() :: {module(), atom()} | nil

  @optional_callbacks header_action_component: 0, description: 0, validate: 2
end
