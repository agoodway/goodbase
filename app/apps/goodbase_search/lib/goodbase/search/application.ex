defmodule GoodBase.Search.Application do
  @moduledoc false
  use Application
  alias GoodBase.Search.{Catalog, Limits, Metrics, Plugin}
  alias GoodBase.Search.Indexing.{Drainer, Target}
  alias GoodBase.Search.Vectors.{Job, Model}

  @behaviour GoodBase.Workloads.Source

  @impl true
  def workloads, do: [{:goodbase_search, :drain}, {:goodbase_search, :vectors}]

  @doc false
  def child_spec(_context) do
    %{id: __MODULE__, type: :supervisor, start: {__MODULE__, :start_link, []}}
  end

  @impl true
  def start(_type, _args), do: start_link()

  @doc false
  def start_link do
    Metrics.register()
    Catalog.validate!()
    Limits.all()
    keys = Enum.map(Target.registered(), & &1.key)

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [key | _] -> raise ArgumentError, "duplicate indexed search key #{key}"
    end

    if map_size(Model.configured()) > 0 do
      if Plugin.umbrella?() do
        GoodBase.PgFlow.start_worker(Job,
          workload: {:goodbase_search, :vectors},
          max_concurrency: 2
        )
      else
        GoodBase.PgFlow.start_plugin_worker("goodbase.search", "search_vectors", Job)
      end
    end

    Supervisor.start_link(children(), strategy: :one_for_one, name: GoodBase.Search.Supervisor)
  end

  defp children do
    drain =
      if Target.async() != [],
        do: GoodBase.Workloads.children(:goodbase_search, :drain, [Drainer]),
        else: []

    [{Task.Supervisor, name: GoodBase.Search.Tasks} | drain]
  end
end
