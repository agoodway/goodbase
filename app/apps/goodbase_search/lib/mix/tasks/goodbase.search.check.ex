defmodule Mix.Tasks.Goodbase.Search.Check do
  @shortdoc "Checks search tables, tracking triggers and the async drain"
  @moduledoc "Runs `GoodBase.Search.Maintenance.check/0` and exits non-zero on problems."
  use Mix.Task
  alias GoodBase.Search.Maintenance
  alias GoodBase.Search.Tasks.Support

  @impl true
  def run(_args) do
    Support.start!()

    case Maintenance.check() do
      {:ok, warnings} -> Mix.shell().info("search ok #{inspect(warnings)}")
      {:error, problems} -> Mix.raise("search check failed: #{inspect(problems)}")
    end
  end
end
