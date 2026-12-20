defmodule Mix.Tasks.Goodbase.Search.Cancel do
  @shortdoc "Stops model recovery without changing the rollback deadline"
  @moduledoc "Usage: `mix goodbase.search.cancel MODEL`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support

  @impl true
  def run(args), do: Support.model(:cancel, args, [])
end
