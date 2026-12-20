defmodule GoodBase.Runtime.Verification.Fact do
  @moduledoc """
  Validates the string-keyed evidence for one metric before run assembly.

  The parent map supplies the metric name and pins the observation, revision
  and root. Population is the size of the eligible set, or null when unknown.
  Samples count covered members. A scoped gap requires a null value even if all
  retained members were measured. Reference omissions alone preserve coverage.
  """

  alias GoodBase.Runtime.Verification.MetricRegistry

  @max_integer 9_007_199_254_740_991
  @codes ~w(unknown_coverage dropped sampled evicted truncated untracked_child capture_disabled
            redacted_selector stale_revision missing_duration equality_denied detector_disabled
            scan_limit unsupported_metric missing_start missing_stop exceptional_root
            trace_active trace_unknown missing_trial expired unpinned_revision active aborted
            timed_out no_unique_root ambiguous_attribution)

  @doc "Checks a single metric, including its denominator and bounded public evidence."
  @spec validate(term(), term()) :: :ok | {:error, :invalid_fact}
  def validate(name, fact) do
    with {:ok, definition} <- MetricRegistry.fetch(name),
         true <- valid_shape?(fact, definition),
         true <- valid_coverage?(fact, name) do
      :ok
    else
      _ -> {:error, :invalid_fact}
    end
  end

  @doc """
  Checks all six metrics after the observation and diagnostic facts are joined.
  Dependent values require a unique root and a consistent completion population.
  """
  @spec validate_set(term()) :: :ok | {:error, :invalid_fact}
  def validate_set(metrics) when is_map(metrics) do
    names = MetricRegistry.names()

    with true <- Enum.sort(Map.keys(metrics)) == names,
         true <- Enum.all?(names, &(validate(&1, metrics[&1]) == :ok)),
         true <- consistent_population?(metrics) do
      :ok
    else
      _ -> {:error, :invalid_fact}
    end
  end

  def validate_set(_), do: {:error, :invalid_fact}

  defp consistent_population?(%{"observation.roots" => %{"value" => 1}} = metrics) do
    queries = metrics["db.queries"]["value"]
    total = metrics["db.total"]
    repeat = metrics["db.repeat"]

    if is_nil(queries) do
      is_nil(total["value"]) and is_nil(repeat["value"])
    else
      total["population"] in [nil, queries] and
        (is_nil(repeat["population"]) or repeat["population"] <= queries)
    end
  end

  defp consistent_population?(metrics) do
    metrics
    |> Map.delete("observation.roots")
    |> Enum.all?(fn {_, fact} -> is_nil(fact["value"]) end)
  end

  defp valid_shape?(
         %{
           "unit" => unit,
           "semantics" => semantics,
           "value" => _,
           "population" => population,
           "samples" => samples,
           "gaps" => _,
           "refs" => refs,
           "omitted_refs" => omitted
         } = fact,
         %{unit: unit, semantics: semantics}
       )
       when map_size(fact) == 8 do
    count?(samples) and (is_nil(population) or (count?(population) and samples <= population)) and
      count?(omitted) and valid_refs?(refs)
  end

  defp valid_shape?(_, _), do: false

  defp valid_coverage?(%{"gaps" => [], "samples" => n, "population" => n, "value" => value}, name) do
    count?(value) and valid_value?(name, value, n)
  end

  defp valid_coverage?(%{"gaps" => [_ | _] = gaps, "value" => nil}, _) do
    Enum.all?(gaps, &valid_gap?/1)
  end

  defp valid_coverage?(_, _), do: false

  defp valid_value?("live_view.handler", _, n), do: n == 1
  defp valid_value?("db.total", value, n), do: n > 0 or value == 0
  defp valid_value?("db.repeat", groups, n), do: groups * 3 <= n
  defp valid_value?(_, value, n), do: value == n

  defp count?(n), do: is_integer(n) and n in 0..@max_integer

  defp valid_gap?(%{"code" => code, "lost" => lost} = gap) when map_size(gap) == 2,
    do: code in @codes and (is_nil(lost) or count?(lost))

  defp valid_gap?(_), do: false

  defp valid_refs?(refs) when is_list(refs) and length(refs) <= 2,
    do:
      Enum.all?(refs, &valid_ref?/1) and refs == Enum.uniq(refs) and
        refs == Enum.sort_by(refs, &{&1["kind"], &1["id"]})

  defp valid_refs?(_), do: false

  defp valid_ref?(%{"kind" => "event", "id" => "ev_" <> hex} = ref) when map_size(ref) == 2,
    do: hex_id?(hex)

  defp valid_ref?(%{"kind" => "finding", "id" => hex} = ref) when map_size(ref) == 2,
    do: hex_id?(hex)

  defp valid_ref?(_), do: false

  defp hex_id?(hex), do: byte_size(hex) == 32 and Regex.match?(~r/\A[0-9a-f]{32}\z/, hex)
end
