defmodule Mix.Tasks.Goodbase.Search.Activate do
  @shortdoc "Activates an evaluated model with rollback protection"
  @moduledoc "Usage: `mix goodbase.search.activate MODEL --evaluated --rollback-seconds 86400`"
  use Mix.Task
  alias GoodBase.Search.Tasks.Support
  @impl true
  def run(args),
    do:
      Support.model(:activate, args,
        evaluated: :boolean,
        rollback_seconds: :integer
      )
end
