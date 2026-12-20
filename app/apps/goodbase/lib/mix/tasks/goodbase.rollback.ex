defmodule Mix.Tasks.Goodbase.Rollback do
  @moduledoc "Runs the umbrella rollback alias with the same range guard as a release."
  use Mix.Task
  alias GoodBase.Plugins.Deployment
  alias Mix.Tasks.Ecto.Rollback
  alias Mix.Tasks.Goodbase.Plugins.Check
  @requirements ["app.config"]
  @impl true
  def run(args) do
    plan = Check.plan!(:release, nil)

    path_args =
      if "--migrations-path" in args do
        []
      else
        Check.migration_paths() |> Enum.flat_map(&["--migrations-path", &1])
      end

    Deployment.rollback!(plan, fn ->
      Rollback.run(path_args ++ args, &GoodBase.Release.rollback_range!/4)
    end)
  end
end
