defmodule GoodBase.Support.Reminders.Workers do
  @moduledoc "Reconciles reminder workers after installation sync, revocation and PgFlow restarts."
  use GenServer

  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.Support.Plugin
  alias PgFlow.WorkerSupervisor

  @doc false
  def start_link(_context), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, reconcile()}
  end

  @impl true
  def handle_info(:reconcile, _), do: {:noreply, reconcile()}

  @impl true
  def terminate(_, _) do
    for {job, _} <- Plugin.definitions().dynamic,
        WorkerSupervisor.find_worker(job),
        do: PgFlow.stop_worker(job)

    :ok
  end

  defp reconcile do
    for {job, _} <- Plugin.definitions().dynamic do
      case {PluginGroup.current(job), WorkerSupervisor.find_worker(job)} do
        {nil, nil} -> :ok
        {nil, _pid} -> PgFlow.stop_worker(job)
        {entry, nil} -> start(entry)
        _ -> :ok
      end
    end

    Process.send_after(self(), :reconcile, 2_000)
    :ok
  end

  defp start(entry) do
    case GoodBase.PgFlow.start_plugin_worker(entry.owner, entry.group, entry.module) do
      {:ok, _} -> :ok
      :disabled -> :ok
      {:error, reason} -> raise "support reminder consumer failed: #{inspect(reason)}"
    end
  end
end
