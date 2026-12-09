defmodule GoodBase.Routines.Supervisor do
  @moduledoc """
  Supervises the Jido instance and, when goodbase runs PgFlow, a one-off task
  that starts a worker for every registered flow and job.

  goodbase starts PgFlow from its own config, before this app starts, so
  routines cannot add its flows to that config. `PgFlow.start_worker/2` adds
  them at runtime instead, and a worker compiles its flow into
  `pgflow.flows` when it starts.
  """

  use Supervisor

  require Logger

  alias GoodBase.Routines.Registry

  @doc "Starts the supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Supervisor.init([GoodBase.Routines.Jido | worker_children()], strategy: :one_for_one)
  end

  # Same check as GoodBase.Application: no PgFlow config (as in test), no workers.
  defp worker_children do
    case Application.get_env(:goodbase, PgFlow) do
      opts when is_list(opts) ->
        [
          Supervisor.child_spec(
            {Task, fn -> start_workers(Registry.flows() ++ Registry.jobs()) end},
            id: :workers
          )
        ]

      _other ->
        []
    end
  end

  @doc """
  Starts a worker for each module with `start_fun` (default
  `PgFlow.start_worker/1`). A worker that fails to start is logged and the
  rest still start, so one broken flow does not take the others down.
  """
  @spec start_workers([module()], (module() -> {:ok, pid()} | {:error, term()})) :: :ok
  def start_workers(modules, start_fun \\ &PgFlow.start_worker/1) do
    Enum.each(modules, fn module ->
      case start_fun.(module) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Routines could not start a worker for #{inspect(module)}: #{inspect(reason)}"
          )
      end
    end)
  end
end
