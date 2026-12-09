defmodule GoodBase.EmailTemplates.Source do
  @moduledoc """
  Behaviour for a group of related email templates.

  A source's template keys must start with `"<key>:"`. A user app lists its
  sources in `config :goodbase, GoodBase.EmailTemplates, sources: [...]`.
  """

  alias GoodBase.EmailTemplates.Template

  @doc "Short identifier used as the prefix of every template key, e.g. `\"accounts\"`."
  @callback key() :: String.t()

  @doc "Human-readable group name on the admin screen."
  @callback name() :: String.t()

  @doc "The templates this source declares."
  @callback templates() :: [Template.t()]
end
