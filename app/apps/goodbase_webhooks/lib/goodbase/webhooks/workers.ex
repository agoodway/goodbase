defmodule GoodBase.Webhooks.Workers do
  @moduledoc "Reconciles dynamic workers after installation sync and PgFlow restarts."
  use GenServer

  alias GoodBase.Webhooks.{Plugin, Supervisor}
  alias PgFlow.WorkerSupervisor

  @doc "Starts the selected node's worker registrar."
  def start_link(_context), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, reconcile()}
  end

  @impl true
  def handle_info(:reconcile, _) do
    {:noreply, reconcile()}
  end

  @impl true
  def terminate(_, _), do: stop_workers()

  defp reconcile do
    if GoodBase.PgFlow.consumer?(:goodbase_webhooks) and Plugin.available?() do
      for job <- Supervisor.jobs(), is_nil(WorkerSupervisor.find_worker(job)), do: start(job)
    else
      stop_workers()
    end

    Process.send_after(self(), :reconcile, 2_000)
    :ok
  end

  defp stop_workers do
    for job <- Supervisor.jobs(), WorkerSupervisor.find_worker(job), do: PgFlow.stop_worker(job)
    :ok
  end

  defp start(job) do
    case GoodBase.PgFlow.start_plugin_worker("goodbase.webhooks", "webhooks", job) do
      {:ok, _} -> :ok
      :disabled -> :ok
      {:error, reason} -> raise "webhook consumer #{inspect(job)} failed: #{inspect(reason)}"
    end
  end
end
