defmodule GoodBase.Templates.Source do
  @moduledoc """
  Behaviour for a group of related templates (of any mix of kinds).

  A source's template keys must start with `"<key>:"`. The key `"layout"` is
  reserved. A user app lists its sources in
  `config :goodbase, GoodBase.Templates, sources: [...]`, and optional upstream
  apps register sources under `config :goodbase, :extra_template_sources`.
  """

  alias GoodBase.Templates.Template

  @doc "Short identifier used as the prefix of every template key, e.g. `\"billing\"`."
  @callback key() :: String.t()

  @doc "Human-readable group name on the admin screen."
  @callback name() :: String.t()

  @doc "The templates this source declares."
  @callback templates() :: [Template.t()]
end
