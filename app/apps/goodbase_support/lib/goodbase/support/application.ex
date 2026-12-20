defmodule GoodBase.Support.Application do
  @moduledoc false

  use Application
  @behaviour GoodBase.Workloads.Source

  alias GoodBase.Support.Reminders.{DeliverJob, SweepJob}

  @workload {:goodbase_support, :reminders}

  @impl true
  def workloads, do: [@workload]

  @impl true
  def start(_type, _args), do: GoodBase.Support.Supervisor.start_link(:umbrella)

  @doc false
  @spec reminder_workers() :: [Supervisor.child_spec()]
  def reminder_workers do
    if GoodBase.PgFlow.consumer?(@workload) do
      [
        Supervisor.child_spec(
          {Task, fn -> start_reminder_workers() end},
          id: :support_reminder_workers,
          restart: :temporary
        )
      ]
    else
      []
    end
  end

  defp start_reminder_workers do
    for job <- [SweepJob, DeliverJob] do
      case GoodBase.PgFlow.start_worker(job, workload: @workload) do
        {:ok, _pid} ->
          :ok

        :disabled ->
          :ok

        {:error, reason} ->
          require Logger
          Logger.warning("Failed to start #{inspect(job)}: #{inspect(reason)}")
      end
    end
  end
end
