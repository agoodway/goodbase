defmodule GoodBase.Runtime.Diagnostics.Reducer.Database do
  @moduledoc false

  @controls ~w(BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE)
  @max_groups 1_000

  @doc "Counts Repo completions and summarizes each timing over its measured samples, including controls."
  def summarize(queries) do
    controls = Enum.count(queries, &control?/1)

    %{
      "completions" => length(queries),
      "controls" => controls,
      "statements" => length(queries) - controls,
      "errors" => Enum.count(queries, &(&1["attrs"]["result"] == "error")),
      "unknown" => Enum.count(queries, &(&1["attrs"]["result"] == "unknown")),
      "other" => Enum.count(queries, &(&1["attrs"]["operation"] in [nil, "other"])),
      "query_us" => timing(queries, "query_us"),
      "queue_us" => timing(queries, "queue_us"),
      "decode_us" => timing(queries, "decode_us"),
      "total_us" => timing(queries, "duration_us")
    }
  end

  @doc "Returns whether the completion represents a transaction control operation."
  def control?(e), do: e["attrs"]["operation"] in @controls

  @doc "Returns one completion and timing summary per Repo in Repo name order."
  def by_repo(queries) do
    queries
    |> Enum.group_by(& &1["attrs"]["repo"])
    |> Enum.sort()
    |> Enum.map(fn {repo, rows} -> Map.put(summarize(rows), "repo", repo) end)
  end

  defp timing(queries, field) do
    measured = for e <- queries, value = measurement(e, field), do: {value, e["event_id"]}
    {max, id} = Enum.max_by(measured, &elem(&1, 0), fn -> {nil, nil} end)
    sum = if measured != [] or queries == [], do: Enum.sum_by(measured, &elem(&1, 0))

    %{
      "sum" => sum,
      "max" => max,
      "max_event_id" => id,
      "samples" => length(measured),
      "population" => length(queries),
      "missing" => length(queries) - length(measured)
    }
  end

  defp measurement(e, "duration_us"), do: valid(e["duration_us"])
  defp measurement(e, field), do: valid(e["attrs"][field])
  defp valid(value) when is_integer(value) and value >= 0, do: value
  defp valid(_), do: nil

  @doc "Summarizes each owner and groups successful SELECTs by parent span, Repo and equality key within this cut."
  def group(owners, keys) do
    {owners, _} =
      Enum.map_reduce(owners, %{}, fn owner, labels ->
        selects = Enum.filter(owner.queries, &select?/1)
        {pairs, labels} = Enum.map_reduce(selects, labels, &label(&1, keys, &2))
        groups = pairs |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.drop([nil, :overflow])

        summary = %{
          db: summarize(owner.queries),
          repos: by_repo(owner.queries),
          groups: groups |> Enum.sort() |> Enum.map(&group_summary/1),
          population: length(selects),
          samples: Enum.sum_by(groups, fn {_, rows} -> length(rows) end),
          overflow: Enum.any?(pairs, &(elem(&1, 0) == :overflow)),
          unknown: Enum.any?(owner.queries, &uncertain?/1)
        }

        {Map.merge(owner, summary), labels}
      end)

    owners
  end

  defp select?(%{"attrs" => %{"operation" => "SELECT", "result" => "ok"}}), do: true
  defp select?(_), do: false

  defp uncertain?(%{"attrs" => %{"result" => "error"}}), do: false

  defp uncertain?(%{"attrs" => attrs}) do
    attrs["operation"] == nil or (attrs["operation"] == "SELECT" and attrs["result"] == "unknown")
  end

  defp label(e, keys, labels) do
    repo = e["attrs"]["repo"]
    key = keys[e["event_id"]]
    pair = {e["parent_span_id"], repo, key}

    cond do
      is_nil(key) or repo in [nil, "other"] or "equality_unavailable" in Map.get(e, "flags", []) ->
        {{nil, e}, labels}

      Map.has_key?(labels, pair) ->
        {{labels[pair], e}, labels}

      map_size(labels) >= @max_groups ->
        {{:overflow, e}, labels}

      true ->
        label = "q#{map_size(labels) + 1}"
        {{label, e}, Map.put(labels, pair, label)}
    end
  end

  defp group_summary({label, [first | _] = queries}) do
    timing = timing(queries, "query_us")

    %{
      "fingerprint" => label,
      "repo" => first["attrs"]["repo"],
      "count" => length(queries),
      "query_us_sum" => timing["sum"],
      "samples" => timing["samples"],
      "method" => "enclosed",
      "sites" => [],
      "missing_sites" => length(queries),
      "evidence" => evidence(queries, timing["max_event_id"])
    }
  end

  @doc "Returns distinct event IDs for the first, optional largest and last entries of a nonempty list."
  def evidence([first | _] = rows, largest) do
    [first["event_id"], largest, List.last(rows)["event_id"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end
end
