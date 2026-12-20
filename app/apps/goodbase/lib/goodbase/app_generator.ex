defmodule GoodBase.AppGenerator do
  @moduledoc """
  Adds an option to `mix goodbase.gen.app`.

  An optional app implements this behaviour when a new product app can depend on
  it, and registers the module while it is active:

      config :goodbase, :extra_app_generators, example: GoodBase.Example.AppGenerator

  Passing the option adds the dependency to the generated `mix.exs` and the
  config to the generated `config/user_app.exs`. When no active app registers an
  option, the task reports it as unknown.
  """

  @doc "The boolean switch, such as `:with_example` for `--with-example`."
  @callback option() :: atom()

  @doc "The dependency entry the generated app depends on (umbrella app atom or `{app, opts}` tuple)."
  @callback dependency() :: atom() | {atom(), keyword()}

  @doc "Elixir source for the end of the generated `config/user_app.exs`, ending in a newline."
  @callback config() :: String.t()
end
