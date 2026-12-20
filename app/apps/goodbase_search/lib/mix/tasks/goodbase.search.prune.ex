defmodule Mix.Tasks.Goodbase.Search.Prune do
  @shortdoc "Previews or removes obsolete versions or expired vectors and history"
  @moduledoc "Usage: `mix goodbase.search.prune KEY [--vectors] [--batch-size 100] [--delete]`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support
  @impl true
  def run(args),
    do: Support.run(:prune, args, batch_size: :integer, delete: :boolean, vectors: :boolean)
end
