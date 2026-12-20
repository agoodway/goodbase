defmodule Mix.Tasks.Goodbase.Search.Stage do
  @shortdoc "Stages a configured embedding model"
  @moduledoc "Usage: `mix goodbase.search.stage MODEL`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support
  @impl true
  def run(args), do: Support.model(:stage, args, [])
end
