defmodule Mix.Tasks.Goodbase.Search.Retry do
  @shortdoc "Gives failed documents another attempt budget"
  @moduledoc "Usage: `mix goodbase.search.retry [KEY] [--batch-size 100]`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support
  @impl true
  def run(args), do: Support.run(:retry, args, batch_size: :integer)
end
