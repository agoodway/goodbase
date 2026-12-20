defmodule GoodBase.Runtime.Inspection.Processes do
  @moduledoc "Local process detail and bounded ranking over one VM enumeration."

  alias GoodBase.Runtime.Inspection.Local

  @scan_limit 10_000
  @sample_limit 512
  @fields [:status, :message_queue_len, :memory, :reductions]
  @statuses [:running, :runnable, :waiting, :suspended, :garbage_collecting, :exiting]
  @metrics %{
    "queue" => "message_queue_len",
    "memory" => "memory_bytes",
    "reductions" => "reductions"
  }

  @doc "Read only the process resolved by the trusted adapter."
  def detail(ctx, id) do
    with {:ok, pid} when is_pid(pid) and node(pid) == node() <- ctx.resolve.(id),
         row when is_map(row) <- read(ctx, pid) do
      {:ok, %{"process" => project(row, id, Local.components(ctx)[pid])}, []}
    else
      {:error, _} = error -> error
      _ -> {:error, :process_gone}
    end
  end

  @doc "Check population before and after listing, retaining at most the requested top K."
  def list(ctx, %{"limit" => limit, "sort" => sort}) do
    count = Map.get_lazy(ctx, :process_count, fn -> :erlang.system_info(:process_count) end)

    with true <- count <= @scan_limit,
         pids = Map.get(ctx, :list_processes, &Process.list/0).(),
         population = length(pids),
         true <- population <= @scan_limit do
      sample(ctx, pids, population, limit, Map.fetch!(@metrics, sort))
    else
      false -> {:error, :scan_limit}
    end
  end

  defp sample(ctx, pids, population, limit, metric) do
    size = min(@sample_limit, population)

    {top, examined, live} =
      pids
      |> Enum.take(size)
      |> Enum.reduce_while({:gb_sets.empty(), 0, 0}, fn pid, acc ->
        if System.monotonic_time(:millisecond) >= ctx.deadline_ms - 1 do
          {:halt, acc}
        else
          {:cont, rank(acc, pid, read(ctx, pid), limit, metric)}
        end
      end)

    if examined == 0 and size > 0 do
      {:error, :timeout}
    else
      result(ctx, top, population, size, examined, live)
    end
  end

  defp rank({top, examined, live}, _, nil, _, _), do: {top, examined + 1, live}

  defp rank({top, examined, live}, pid, row, limit, metric) do
    ranked = :gb_sets.add({-Map.fetch!(row, metric), pid, row}, top)
    keep = if live < limit, do: ranked, else: elem(:gb_sets.take_largest(ranked), 1)
    {keep, examined + 1, live + 1}
  end

  defp result(ctx, top, population, size, examined, live) do
    components = Local.components(ctx)

    {rows, refs} =
      top
      |> :gb_sets.to_list()
      |> Enum.map(fn {_, pid, row} ->
        {id, gaps} = Local.reference(ctx, pid, "processes")
        {project(row, id, components[pid]), gaps}
      end)
      |> Enum.unzip()

    gaps =
      Local.gap("processes", "sample_limit", population - size) ++
        Local.gap("processes", "timeout", size - examined) ++
        Local.gap("processes", "process_gone", examined - live) ++
        Local.gap("processes", "row_limit", live - length(rows)) ++ List.flatten(refs)

    data = %{
      "processes" => rows,
      "population_at_start" => population,
      "examined" => examined,
      "returned" => length(rows),
      "total" => if(examined == population, do: live)
    }

    {:ok, data, gaps}
  end

  defp project(row, id, component),
    do: Map.merge(row, %{"process_id" => id, "component_id" => component})

  defp read(ctx, pid) when is_pid(pid) and node(pid) == node() do
    case Map.get(ctx, :process_info, &Process.info/2).(pid, @fields) do
      nil ->
        nil

      info ->
        %{
          "status" => status(info[:status]),
          "message_queue_len" => info[:message_queue_len],
          "memory_bytes" => info[:memory],
          "reductions" => info[:reductions]
        }
    end
  end

  defp status(value) when value in @statuses, do: Atom.to_string(value)
  defp status(_), do: "unknown"
end
