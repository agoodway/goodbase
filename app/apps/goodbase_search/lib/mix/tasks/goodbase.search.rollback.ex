defmodule Mix.Tasks.Goodbase.Search.Rollback do
  @shortdoc "Catches up the previous model and rolls back when ready"
  @moduledoc "Usage: `mix goodbase.search.rollback MODEL [--limit 32]`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support
  @impl true
  def run(args), do: Support.model(:rollback, args, limit: :integer)
end
