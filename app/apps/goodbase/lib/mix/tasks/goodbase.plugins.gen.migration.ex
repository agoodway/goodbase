defmodule Mix.Tasks.Goodbase.Plugins.Gen.Migration do
  @moduledoc "Generates missing reviewed Ecto wrappers from committed history."
  use Mix.Task
  alias GoodBase.Plugins.History
  alias Mix.Tasks.Goodbase.Plugins.Check
  @shortdoc "Generate plugin migrations for ID --app OWNER"
  @requirements ["app.config"]
  @impl true
  def run([id, "--app", owner]) do
    Check.plan!(id, owner)
    |> History.generate!(id)
    |> Enum.each(fn path -> Mix.shell().info(path) end)
  end

  def run(_), do: Mix.raise("expected ID --app OWNER")
end
