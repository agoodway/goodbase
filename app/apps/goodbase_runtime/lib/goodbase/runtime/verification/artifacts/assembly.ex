defmodule GoodBase.Runtime.Verification.Artifacts.Assembly do
  @moduledoc "Joins ordered driver outcomes to authorized, single-revision trial projections."

  alias GoodBase.Runtime.Verification.Fact
  alias GoodBase.Runtime.Verification.MetricRegistry

  @metrics ~w(observation.roots observation.exceptions live_view.handler db.queries db.total db.repeat)
  @identity ~w(runtime_id epoch environment build_id)
  @window ~w(revision started_at ended_at root_id root_event_id)
  @fields Enum.sort(
            @identity ++
              @window ++
              ~w(observation_id worktree_id process_id view_id emitter_id span_id repos metrics)
          )

  @doc "Assembles a run before digest calculation. No projection may supply its own oracle outcome."
  @spec assemble(map(), list(), String.t()) :: {:ok, map()} | {:error, :invalid_trial}
  def assemble(%{"samples" => samples, "workload" => workload}, trials, now)
      when is_list(trials) and length(samples) == length(trials) do
    with %{} = first <- Enum.find(trials, &is_map/1),
         identity = Map.take(first, @identity),
         true <- consistent?(samples, trials, identity) do
      projected = Enum.zip(samples, trials) |> Enum.with_index(1) |> Enum.map(&sample/1)

      run =
        identity
        |> Map.delete("epoch")
        |> Map.merge(%{
          "schema" => "gb.runtime.run.v1",
          "workload" => workload,
          "frozen_at" => now,
          "samples" => projected
        })

      {:ok, run}
    else
      _ -> {:error, :invalid_trial}
    end
  end

  def assemble(_, _, _), do: {:error, :invalid_trial}

  defp consistent?(samples, trials, identity) do
    Enum.all?(Enum.zip(samples, trials), &matches?(&1, identity)) and
      Enum.sum(for %{"examined" => count} <- trials, do: count) <= 50_000
  end

  defp matches?({%{"observation_id" => nil}, nil}, _), do: true

  defp matches?({%{"observation_id" => id}, %{"observation_id" => id} = trial}, identity)
       when is_binary(id) do
    "obs_" <> <<epoch::binary-size(32), _::binary>> = id

    Map.take(trial, @identity) == identity and identity["epoch"] == "ep_" <> epoch and
      Map.get(trial, "examined", 0) in 0..10_000 and
      Enum.sort(Map.keys(Map.delete(trial, "examined"))) == @fields and
      matching_repos?(trial) and Fact.validate_set(trial["metrics"]) == :ok
  end

  defp matches?(_, _), do: false

  defp matching_repos?(%{"environment" => nil}), do: true

  defp matching_repos?(%{"environment" => %{"capture" => %{"repos" => repos}}, "repos" => repos}),
    do: true

  defp matching_repos?(_), do: false

  defp sample({{driver, nil}, index}) do
    metrics =
      Map.new(@metrics, fn name ->
        {:ok, definition} = MetricRegistry.fetch(name)

        {name,
         %{
           "value" => nil,
           "unit" => definition.unit,
           "semantics" => definition.semantics,
           "refs" => [],
           "omitted_refs" => 0
         }}
      end)

    driver
    |> Map.merge(Map.new(@window, &{&1, nil}))
    |> Map.put("metrics", metrics)
    |> Map.put("gaps", [gap(index, "missing_trial", ["workload" | @metrics])])
  end

  defp sample({{driver, trial}, index}) do
    metrics =
      Map.new(trial["metrics"], fn {name, fact} ->
        {name, Map.take(fact, ~w(value unit semantics refs omitted_refs))}
      end)

    driver
    |> Map.merge(Map.take(trial, @window))
    |> Map.put("metrics", metrics)
    |> Map.put("gaps", warnings(driver, trial, index) ++ metric_gaps(trial["metrics"], index))
  end

  defp warnings(driver, trial, index) do
    for {true, code, scope} <- [
          {driver["outcome"] == "unknown", "unknown_oracle", "workload"},
          {is_nil(trial["environment"]), "not_comparable", "comparison"},
          {is_nil(trial["build_id"]), "build_unavailable", "comparison"}
        ],
        do: gap(index, code, [scope])
  end

  defp gap(index, code, affects),
    do: %{"trial" => index, "code" => code, "affects" => affects, "lost" => nil}

  defp metric_gaps(metrics, index) do
    losses = for name <- @metrics, loss <- metrics[name]["gaps"], do: {loss, name}

    losses
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map(fn {loss, names} ->
      affected = Enum.uniq(names)
      scopes = if "observation.roots" in affected, do: ["workload" | affected], else: affected
      Map.merge(loss, %{"trial" => index, "affects" => scopes})
    end)
  end
end
