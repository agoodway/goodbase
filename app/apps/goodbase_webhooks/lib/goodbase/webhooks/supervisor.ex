defmodule GoodBase.Webhooks.Supervisor do
  @moduledoc """
  Supervises the vault on every node and starts webhook jobs only on
  nodes selected to consume the `goodbase_webhooks` workload.
  """

  use Supervisor

  require Logger

  @behaviour GoodBase.Workloads.Source
  @workload :goodbase_webhooks

  @jobs [
    GoodBase.Webhooks.DeliverJob,
    GoodBase.Webhooks.Inbound.ProcessJob,
    GoodBase.Webhooks.SweepJob,
    GoodBase.Webhooks.RetentionJob
  ]

  @doc "Dynamic jobs shared by both startup paths."
  def jobs, do: @jobs

  @impl true
  def workloads, do: [@workload]

  @doc "Starts the supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    GoodBase.Webhooks.Application.prepare!()
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(context) when is_map(context),
    do: Supervisor.init([GoodBase.Webhooks.Vault], strategy: :one_for_one)

  def init(_opts) do
    Supervisor.init([GoodBase.Webhooks.Vault | worker_children()], strategy: :one_for_one)
  end

  defp worker_children do
    if GoodBase.PgFlow.consumer?(@workload) do
      [Supervisor.child_spec({Task, fn -> start_workers(@jobs) end}, id: :workers)]
    else
      []
    end
  end

  @doc """
  Starts a worker for each module with `start_fun` (default
  `start_worker/1`). A worker that fails to start is logged and the rest
  still start.
  """
  @spec start_workers([module()], (module() -> {:ok, pid()} | {:error, term()} | :disabled)) ::
          :ok
  def start_workers(modules, start_fun \\ &start_worker/1) do
    Enum.each(modules, fn module ->
      case start_fun.(module) do
        {:ok, _pid} ->
          :ok

        :disabled ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Webhooks could not start a worker for #{inspect(module)}: #{inspect(reason)}"
          )
      end
    end)
  end

  @doc """
  Starts a worker for `module` via `GoodBase.PgFlow.start_worker/2`, ensuring
  `NOTIFY` signaling is wired when `signal_strategy: :notify` is active.
  """
  @spec start_worker(module()) :: {:ok, pid()} | {:error, term()} | :disabled
  def start_worker(module) do
    GoodBase.PgFlow.start_worker(module, workload: @workload)
  end
end
