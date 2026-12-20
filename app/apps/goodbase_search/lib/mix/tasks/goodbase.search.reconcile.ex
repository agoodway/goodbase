defmodule Mix.Tasks.Goodbase.Search.Reconcile do
  @shortdoc "Repairs missing, orphaned and stale documents and reports failures"
  @moduledoc "Usage: `mix goodbase.search.reconcile products`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support

  @impl true
  def run(args), do: Support.run(:reconcile, args, batch_size: :integer)
end
