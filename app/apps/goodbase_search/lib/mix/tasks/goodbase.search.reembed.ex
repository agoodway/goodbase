defmodule Mix.Tasks.Goodbase.Search.Reembed do
  @shortdoc "Backfills one embedding batch"
  @moduledoc "Usage: `mix goodbase.search.reembed MODEL [--limit 32]`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support
  @impl true
  def run(args), do: Support.model(:reembed, args, limit: :integer)
end
