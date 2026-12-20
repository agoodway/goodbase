defmodule Mix.Tasks.Goodbase.Search.Status do
  @shortdoc "Shows indexing state for a resource or collection"
  @moduledoc "Usage: `mix goodbase.search.status products`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support

  @impl true
  def run(args), do: Support.run(:status, args, account_id: :string)
end
