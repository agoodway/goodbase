defmodule GoodBase.Runtime.Verification.Evaluator.Input do
  @moduledoc """
  Closed v1 run and policy contracts for already decoded JSON values.
  """

  alias GoodBase.Runtime.Verification.MetricRegistry

  @max 9_007_199_254_740_991
  @metrics MetricRegistry.names()
  @targets ["comparison", "workload" | @metrics]
  @codes ~w(unknown_coverage dropped sampled evicted truncated untracked_child capture_disabled
            redacted_selector stale_revision missing_duration equality_denied detector_disabled
            scan_limit unsupported_metric missing_start missing_stop exceptional_root
            trace_active trace_unknown missing_trial expired unpinned_revision active aborted
            timed_out no_unique_root ambiguous_attribution unknown_oracle not_comparable build_unavailable)
  @workload_labels ~w(id driver fixture action oracle profile)
  @env_labels ~w(environment otp elixir db_profile)

  @doc "Checks policy shape, mode-specific operators and candidate reducer cardinality."
  @spec policy?(term(), atom(), pos_integer()) :: boolean()
  def policy?(%{"schema" => "gb.runtime.policy.v1", "checks" => checks} = policy, mode, trials)
      when map_size(policy) == 2 and length(checks) in 1..16 do
    Enum.all?(checks, &check?(&1, mode, trials)) and unique?(Enum.map(checks, & &1["id"]))
  end

  def policy?(_, _, _), do: false

  defp check?(
         %{"id" => id, "metric" => metric, "reduce" => reduce, "test" => test, "limit" => limit} =
           check,
         mode,
         trials
       )
       when map_size(check) == 5 and limit in -@max..@max do
    label?(id) and metric in @metrics and reducer?(reduce, trials) and
      ((test in ~w(eq gte lte) and limit >= 0) or
         (mode == :compare and test in ~w(delta_lte change_bp_lte)))
  end

  defp check?(_, _, _), do: false

  defp reducer?("max", _), do: true
  defp reducer?("median", trials), do: trials in [3, 5, 7, 9]
  defp reducer?(_, _), do: false

  @doc "Checks a decoded run before the evaluator verifies its digest."
  @spec run?(term()) :: boolean()
  def run?(%{"schema" => "gb.runtime.run.v1", "samples" => samples} = run)
      when map_size(run) == 8 and length(samples) in 1..10 do
    keys?(run, ~w(schema samples run_id workload runtime_id build_id environment frozen_at)) and
      run_ids?(run) and
      timestamp?(run["frozen_at"]) and workload?(run["workload"], length(samples)) and
      environment?(run["environment"]) and samples?(samples) and
      IO.iodata_length(Jason.encode_to_iodata!(run)) <= 262_144
  end

  def run?(_), do: false

  defp run_ids?(run) do
    matches?(run["run_id"], ~r/\Arun_[0-9a-f]{64}\z/) and
      matches?(run["runtime_id"], ~r/\Ari_[0-9a-f]{32}\z/) and
      nullable_match?(run["build_id"], ~r/\A[a-zA-Z0-9_.-]{1,128}\z/)
  end

  @doc "Requires a real UTC timestamp with exactly six fractional digits."
  @spec timestamp?(term()) :: boolean()
  def timestamp?(time) do
    matches?(time, ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z\z/) and
      match?({:ok, _, 0}, DateTime.from_iso8601(time))
  end

  defp workload?(
         %{
           "version" => version,
           "trials" => n,
           "warmups" => warmups,
           "concurrency" => 1,
           "root" => %{"event" => event, "view" => view} = root
         } = workload,
         n
       )
       when map_size(workload) == 11 and map_size(root) == 2 and version in 1..@max and
              warmups in 0..10 do
    label?(event) and label?(view) and Enum.all?(@workload_labels, &label?(workload[&1]))
  end

  defp workload?(_, _), do: false

  defp environment?(nil), do: true

  defp environment?(%{"capture" => capture} = env) when map_size(env) == 5 do
    Enum.all?(@env_labels, &label?(env[&1])) and capture?(capture)
  end

  defp environment?(_), do: false

  defp capture?(
         %{"scope" => scope, "trace" => trace, "equality" => equality, "repos" => repos} = capture
       )
       when map_size(capture) == 4 and is_boolean(equality) and is_list(repos) do
    label?(scope) and trace in ~w(on off unknown) and Enum.all?(repos, &label?/1) and
      unique?(repos)
  end

  defp capture?(_), do: false

  defp samples?(samples) do
    indexed = Enum.with_index(samples, 1)

    Enum.all?(indexed, fn {sample, trial} -> sample?(sample, trial) end) and
      same_epoch?(samples) and consistent_coverage?(indexed)
  end

  defp same_epoch?(samples) do
    ids = for sample <- samples, id = sample["observation_id"], do: id
    unique?(ids) and length(Enum.uniq_by(ids, &binary_part(&1, 4, 32))) <= 1
  end

  defp sample?(sample, trial) do
    keys?(
      sample,
      ~w(observation_id outcome revision started_at ended_at root_id root_event_id metrics gaps)
    ) and
      sample_ids?(sample) and window?(sample["started_at"], sample["ended_at"]) and
      sample["outcome"] in ~w(ok failed unknown) and metrics?(sample["metrics"]) and
      is_list(sample["gaps"]) and Enum.all?(sample["gaps"], &gap?(&1, trial))
  end

  defp sample_ids?(sample) do
    nullable_match?(sample["observation_id"], ~r/\Aobs_[0-9a-f]{32}_[0-9a-f]{32}\z/) and
      nullable_match?(sample["revision"], ~r/\Arev_[0-9a-f]{32}\z/) and
      nullable_match?(sample["root_id"], ~r/\Aroot_[0-9a-f]{32}\z/) and
      nullable_match?(sample["root_event_id"], ~r/\Aev_[0-9a-f]{32}\z/)
  end

  defp window?(start, stop) do
    (is_nil(start) or timestamp?(start)) and (is_nil(stop) or timestamp?(stop)) and
      (is_nil(start) or is_nil(stop) or start <= stop)
  end

  defp metrics?(metrics) do
    keys?(metrics, @metrics) and Enum.all?(@metrics, &metric?(&1, metrics[&1]))
  end

  defp metric?(
         name,
         %{
           "value" => value,
           "unit" => unit,
           "semantics" => semantics,
           "refs" => refs,
           "omitted_refs" => omitted
         } = metric
       )
       when map_size(metric) == 5 and omitted in 0..@max and length(refs) <= 2 do
    {:ok, definition} = MetricRegistry.fetch(name)

    definition.unit == unit and label?(semantics) and optional_count?(value) and
      Enum.all?(refs, &reference?/1) and unique?(refs)
  end

  defp metric?(_, _), do: false

  defp reference?(%{"kind" => "event", "id" => id} = ref) when map_size(ref) == 2,
    do: matches?(id, ~r/\Aev_[0-9a-f]{32}\z/)

  defp reference?(%{"kind" => "finding", "id" => id} = ref) when map_size(ref) == 2,
    do: matches?(id, ~r/\A[0-9a-f]{32}\z/)

  defp reference?(_), do: false

  defp gap?(%{"trial" => n, "code" => code, "affects" => affects, "lost" => lost} = gap, trial)
       when map_size(gap) == 4 and length(affects) in 1..8 do
    n in [nil, trial] and code in @codes and optional_count?(lost) and unique?(affects) and
      Enum.all?(affects, &(&1 in @targets))
  end

  defp gap?(_, _), do: false

  defp consistent_coverage?(indexed) do
    global = for {sample, _} <- indexed, gap <- sample["gaps"], is_nil(gap["trial"]), do: gap

    Enum.all?(indexed, fn {sample, _} ->
      gaps = global ++ sample["gaps"]
      affected = MapSet.new(Enum.flat_map(gaps, & &1["affects"]))
      metrics = sample["metrics"]

      Enum.all?(@metrics, &(is_nil(metrics[&1]["value"]) == MapSet.member?(affected, &1))) and
        population?(metrics) and provenance?(sample, gaps)
    end)
  end

  defp population?(%{"observation.roots" => %{"value" => 1}} = metrics) do
    queries = metrics["db.queries"]["value"]
    total = metrics["db.total"]["value"]
    groups = metrics["db.repeat"]["value"]

    case queries do
      nil -> is_nil(total) and is_nil(groups)
      0 -> total in [nil, 0] and groups in [nil, 0]
      n -> is_nil(groups) or groups * 3 <= n
    end
  end

  defp population?(metrics) do
    metrics
    |> Map.delete("observation.roots")
    |> Enum.all?(fn {_, metric} -> is_nil(metric["value"]) end)
  end

  defp provenance?(%{"observation_id" => nil} = sample, gaps) do
    sample["outcome"] == "unknown" and Enum.any?(gaps, &(&1["code"] == "missing_trial")) and
      Enum.all?(~w(revision started_at ended_at root_id root_event_id), &is_nil(sample[&1])) and
      is_nil(sample["metrics"]["observation.roots"]["value"])
  end

  defp provenance?(sample, _gaps) do
    roots = sample["metrics"]["observation.roots"]["value"]
    pinned = Enum.all?(~w(revision started_at ended_at), &is_binary(sample[&1]))

    unique = roots == 1

    (pinned or is_nil(roots)) and unique == is_binary(sample["root_id"]) and
      unique == is_binary(sample["root_event_id"])
  end

  defp optional_count?(value), do: is_nil(value) or value in 0..@max
  defp unique?(list), do: Enum.uniq(list) == list

  defp keys?(map, keys),
    do: is_map(map) and map_size(map) == length(keys) and Enum.all?(keys, &Map.has_key?(map, &1))

  defp label?(value), do: matches?(value, ~r/\A[a-zA-Z0-9_.-]{1,64}\z/)
  defp nullable_match?(value, regex), do: is_nil(value) or matches?(value, regex)
  defp matches?(value, regex), do: is_binary(value) and Regex.match?(regex, value)
end
