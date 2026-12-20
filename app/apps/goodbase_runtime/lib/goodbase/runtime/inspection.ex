defmodule GoodBase.Runtime.Inspection do
  @moduledoc "Bounded P1 reads for an authorized local context and normalized parameters."

  alias GoodBase.Runtime.Inspection.Processes
  alias GoodBase.Runtime.Inspection.Summary
  alias GoodBase.Runtime.Inspection.Supervision
  alias GoodBase.Runtime.Inspection.Worker

  @doc "Collects approved fields and coverage gaps for the common envelope."
  @spec handle(map(), String.t(), map()) :: {:ok, map(), list()} | {:error, atom()}
  def handle(ctx, operation, params) do
    Worker.run(ctx.deadline_ms, fn -> collect(ctx, operation, params) end)
  end

  defp collect(ctx, "overview", _), do: Summary.overview(ctx)
  defp collect(ctx, "health", _), do: Summary.health(ctx)
  defp collect(ctx, "supervision", params), do: Supervision.collect(ctx, params)
  defp collect(ctx, "processes", params), do: Processes.list(ctx, params)
  defp collect(ctx, "process", %{"id" => id}), do: Processes.detail(ctx, id)
  defp collect(_, _, _), do: {:error, :unsupported}
end
