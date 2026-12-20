defmodule Mix.Tasks.Goodbase.Search.Reindex do
  @shortdoc "Starts or resumes a checkpointed backfill"
  @moduledoc "Usage: `mix goodbase.search.reindex products [--batch-size 500] [--restart]`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support

  @impl true
  def run(args) do
    Support.run(:reindex, args, batch_size: :integer, max_batches: :integer, restart: :boolean)
  end
end
