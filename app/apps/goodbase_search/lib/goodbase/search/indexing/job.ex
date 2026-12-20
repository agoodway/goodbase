defmodule GoodBase.Search.Indexing.Job do
  @moduledoc """
  PgFlow job enqueued after a committed async request to shorten the wait.
  Correctness never depends on it: `GoodBase.Search.Indexing.Drainer` drains
  the same durable work on a timer.
  """
  use PgFlow.Job
  @behaviour GoodBase.PgFlow.PluginGroup
  alias GoodBase.Search.Indexing.Pipeline
  alias GoodBase.Search.Plugin

  @job queue: :goodbase_search_drain, max_attempts: 1, timeout: 300

  @impl true
  def definitions, do: %{jobs: [], flows: [], dynamic: [{__MODULE__, [scope: :installation]}]}

  perform do
    &__MODULE__.execute_authorized/2
  end

  @doc "Declare the authorized PgFlow entry point."
  def __authorized_steps__, do: %{job: :execute_authorized}

  @doc "Check the deployment before processing a wakeup."
  def execute_authorized(input, context) do
    Plugin.execute(__MODULE__, input, context, fn ->
      counts = Pipeline.drain_once()
      Map.new(counts, fn {outcome, count} -> {Atom.to_string(outcome), count} end)
    end)
  end
end
