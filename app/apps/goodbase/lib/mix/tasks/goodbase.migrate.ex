defmodule Mix.Tasks.Goodbase.Migrate do
  @moduledoc """
  Runs `ecto.migrate` across every active umbrella app and admitted dependency
  app that owns `GoodBase.Repo` migrations, in timestamp order.
  """
  use Mix.Task

  alias Mix.Tasks.Ecto.Migrate
  alias Mix.Tasks.Goodbase.Plugins.Check

  @shortdoc "Run migrations across active umbrella apps and plugin dependencies"
  @requirements ["app.config"]

  @impl true
  def run(args) do
    path_args =
      Check.migration_paths()
      |> Enum.flat_map(&["--migrations-path", &1])

    Migrate.run(path_args ++ args)
  end
end
