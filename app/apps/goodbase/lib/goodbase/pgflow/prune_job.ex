defmodule GoodBase.PgFlow.PruneJob do
  @moduledoc """
  Daily at 05:05, deletes finished PgFlow runs older than seven days for the
  queues listed under `config :goodbase, :extra_pgflow_prune`.

  The key is keyword-merged, so each app lists its own queue slugs:

      config :goodbase, :extra_pgflow_prune, my_app: ["my_sweep"]

  `key: false` removes an entry. Runs of unlisted queues are never deleted.
  """
  use PgFlow.Job

  alias GoodBase.Repo
  alias PgFlow.Queries.Flows

  @retention_hours 7 * 24

  @job queue: :pgflow_prune, max_attempts: 1, timeout: 300, cron: "5 5 * * *"

  perform do
    fn _input, _ctx -> run() end
  end

  @doc "Prunes the listed queues and returns the number of deleted runs."
  @spec run() :: %{deleted_runs: non_neg_integer()}
  def run do
    # PgFlow treats an empty list as every flow.
    case slugs() do
      [] ->
        %{deleted_runs: 0}

      slugs ->
        {:ok, result} = Flows.prune_data(Repo, @retention_hours, flow_slugs: slugs)
        Map.take(result, [:deleted_runs])
    end
  end

  defp slugs do
    for {_app, slugs} when is_list(slugs) <-
          Application.get_env(:goodbase, :extra_pgflow_prune, []),
        slug <- slugs,
        uniq: true,
        do: slug
  end
end
