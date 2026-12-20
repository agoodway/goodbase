defmodule GoodBase.DataMigration.Job do
  @moduledoc "Runs one fenced batch per delivery. Empty cron ticks only dispatch work."
  use PgFlow.Job
  alias GoodBase.DataMigration.{Dispatcher, Runner}
  alias GoodBase.PgFlow.Telemetry

  @job queue: :data_migration, max_attempts: 1, timeout: 120, cron: "* * * * *"
  perform do
    fn input, ctx -> Telemetry.perform(__MODULE__, ctx, fn -> run(input, ctx) end) end
  end

  defp run(input, _) when input == %{} do
    result(Dispatcher.sweep())
  end

  defp run(%{"run_id" => id}, %{run_id: job}) do
    with true <- Dispatcher.consumer?() and Dispatcher.take_delivery(id, job),
         {:ok, %{status: status}} when status in [:pending, :retry] <- Runner.step(id, :job) do
      result(Dispatcher.reschedule(id))
    else
      _ -> %{}
    end
  end

  defp result({:error, _}), do: {:error, :enqueue_failed}
  defp result(_), do: %{}
end
