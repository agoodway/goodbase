defmodule GoodBase.Workflows do
  @moduledoc """
  Reads pgflow's state for the people who operate the installation: overview
  numbers, flow and job definitions, workers and runs.

  Every read covers the whole installation, across accounts, so only admin
  screens call these. pgflow does not know about accounts.
  """

  alias GoodBase.Repo

  @doc "Worker health, 24-hour run totals, runs in progress and queued tasks."
  @spec overview() :: PgFlow.OverviewMetrics.t()
  def overview do
    {:ok, metrics} = PgFlow.Metrics.overview(Repo)
    metrics
  end

  @doc "Every stored flow and job definition with its 24-hour statistics, by slug."
  @spec list_definitions() :: [PgFlow.DefinitionSummary.t()]
  def list_definitions do
    {:ok, flows} = PgFlow.Definitions.list_flows(Repo, limit: 500)
    {:ok, jobs} = PgFlow.Definitions.list_jobs(Repo, limit: 500)
    Enum.sort_by(flows ++ jobs, & &1.flow_slug)
  end

  @doc "The slugs of every stored definition, sorted."
  @spec definition_slugs() :: [String.t()]
  def definition_slugs, do: Enum.map(list_definitions(), & &1.flow_slug)

  @doc "Workers with their health and queue load, newest heartbeat first."
  @spec list_workers(keyword()) :: [PgFlow.WorkerSummary.t()]
  def list_workers(opts \\ []) do
    {:ok, workers} = PgFlow.Workers.list(Repo, limit: Keyword.get(opts, :limit, 50))
    workers
  end

  @doc """
  Run summaries, newest first.

  Options: `:status` (`"started"`, `"completed"` or `"failed"`), `:flow_slug`,
  `:after` (the id of the last run of the previous page) and `:limit`.
  """
  @spec list_runs(keyword()) :: [PgFlow.RunSummary.t()]
  def list_runs(opts \\ []) do
    opts =
      [
        status: opts[:status],
        flow_slug: opts[:flow_slug],
        cursor: opts[:after],
        limit: Keyword.get(opts, :limit, 50)
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    case PgFlow.Runs.list(Repo, opts) do
      {:ok, runs} -> runs
      {:error, :invalid_id} -> []
    end
  end

  @doc "A run with its step states in execution order."
  @spec get_run(String.t()) :: {:ok, PgFlow.Schema.Run.t()} | {:error, :not_found}
  def get_run(id) do
    case PgFlow.Runs.get_with_states(Repo, id) do
      {:ok, run} -> {:ok, run}
      {:error, _reason} -> {:error, :not_found}
    end
  end
end
