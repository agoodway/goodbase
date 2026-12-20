defmodule GoodBase.PgFlow.Telemetry do
  @moduledoc """
  Synchronous telemetry for PgFlow jobs. The label is the job's queue slug.

  `[:goodbase, :jobs, :enqueue]` reports the enqueue result in the caller's
  transaction. A successful run ID does not imply commit or delivery.
  `[:goodbase, :jobs, :perform]` spans one attempt, including retries.
  Neither event carries job input, output or failure details.
  """

  @doc "Calls PgFlow.enqueue/2 and reports its result even when workers are disabled."
  @spec enqueue(module(), map()) :: {:ok, String.t()} | {:error, term()}
  def enqueue(job, input) do
    PgFlow.enqueue(job, input)
  catch
    kind, reason ->
      emit_enqueue(job, %{result: failure_class(kind)})
      :erlang.raise(kind, reason, __STACKTRACE__)
  else
    {:ok, id} = result ->
      emit_enqueue(job, %{result: :ok, run_id: run_id(id)})
      result

    {:error, _} = result ->
      emit_enqueue(job, %{result: :error})
      result
  end

  defp failure_class(:error), do: :exception
  defp failure_class(kind), do: kind

  defp emit_enqueue(job, metadata) do
    :telemetry.execute(
      [:goodbase, :jobs, :enqueue],
      %{count: 1},
      Map.put(metadata, :label, label(job))
    )
  end

  defp label(job) do
    case job.__pgflow_slug__() do
      slug when is_atom(slug) -> slug
      _ -> :other
    end
  catch
    _, _ -> :other
  end

  defp run_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  @doc "Runs a job callback once, preserving its return value or original failure."
  @spec perform(module(), PgFlow.Context.t(), (-> result)) :: result when result: term()
  def perform(job, %PgFlow.Context{task_index: index, attempt: attempt} = ctx, fun)
      when is_integer(index) and index >= 0 and is_integer(attempt) and attempt > 0 do
    metadata = %{
      label: label(job),
      run_id: run_id(ctx.run_id),
      task_index: index,
      attempt: attempt
    }

    span(metadata, fun, make_ref())
  end

  def perform(_job, _ctx, fun), do: fun.()

  # telemetry.span publishes the reason and stack on exceptions. Keep the
  # original private until the redacted terminal has been dispatched.
  defp span(metadata, fun, key) do
    :telemetry.span([:goodbase, :jobs, :perform], metadata, fn ->
      {invoke(fun, key), metadata}
    end)
  catch
    kind, :redacted ->
      {reason, stack} = Process.delete(key)
      :erlang.raise(kind, reason, stack)
  end

  defp invoke(fun, key) do
    fun.()
  catch
    kind, reason ->
      Process.put(key, {reason, __STACKTRACE__})
      :erlang.raise(kind, :redacted, [])
  end
end
