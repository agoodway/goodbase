defmodule GoodBase.Runtime.Verification.Evaluator.Check do
  @moduledoc """
  Reduces complete series independently and evaluates one exact integer requirement.
  """

  alias GoodBase.Runtime.Verification.MetricRegistry

  @doc "Builds one ordered policy row from the unclipped evidence."
  @spec evaluate(map(), map()) :: map()
  def evaluate(check, evidence) do
    {:ok, definition} = MetricRegistry.fetch(check["metric"])

    results =
      Map.new(evidence.sides, fn {side, run} ->
        {side, reduce(run["samples"], side, check, evidence.gaps)}
      end)

    b = results["baseline"]
    c = results["candidate"]

    delta =
      if evidence.comparable and is_integer(b.value) and is_integer(c.value),
        do: c.value - b.value

    change = if delta && b.value != 0, do: [Integer.to_string(10_000 * delta), b.value]
    reasons = reasons(check, b, c, evidence.comparable)
    {refs, omitted} = references(b, c)

    Map.merge(check, %{
      "unit" => definition.unit,
      "baseline_values" => b[:values],
      "candidate_values" => c.values,
      "baseline" => b[:value],
      "candidate" => c.value,
      "delta" => delta,
      "change_bp" => change,
      "status" => status(check, c.value, b[:value], delta, reasons),
      "reasons" => reasons,
      "refs" => refs,
      "omitted_refs" => omitted
    })
  end

  defp reduce(samples, side, check, gaps) do
    metric = check["metric"]
    relevant = Enum.filter(gaps, &(&1["side"] == side and metric in &1["affects"]))

    values =
      for {sample, n} <- Enum.with_index(samples, 1) do
        unless Enum.any?(relevant, &(&1["trial"] in [nil, n])),
          do: sample["metrics"][metric]["value"]
      end

    value = if relevant == [], do: aggregate(values, check["reduce"])
    index = Enum.find_index(values, &(&1 == value))
    {refs, omitted} = supporting_refs(samples, index, side, metric)

    %{
      values: values,
      value: value,
      refs: refs,
      omitted: omitted,
      reasons: Enum.map(relevant, & &1["code"])
    }
  end

  defp aggregate(values, "max"), do: Enum.max(values)

  defp aggregate(values, "median") when length(values) in [3, 5, 7, 9],
    do: values |> Enum.sort() |> Enum.at(div(length(values), 2))

  defp aggregate(_, "median"), do: nil

  defp supporting_refs(_, nil, _, _), do: {[], 0}

  defp supporting_refs(samples, index, side, metric) do
    sample = Enum.at(samples, index)
    measurement = sample["metrics"][metric]
    root = if id = sample["root_event_id"], do: [%{"kind" => "event", "id" => id}], else: []

    refs =
      for ref <- Enum.uniq(root ++ measurement["refs"]),
          do: Map.merge(ref, %{"side" => side, "trial" => index + 1})

    {refs, measurement["omitted_refs"]}
  end

  defp references(b, c) do
    refs = (b[:refs] || []) ++ c.refs
    selected = if length(refs) > 4, do: Enum.take(b.refs, 2) ++ Enum.take(c.refs, 2), else: refs
    sorted = Enum.sort_by(selected, &{&1["side"], &1["trial"], &1["kind"], &1["id"]})
    {sorted, (b[:omitted] || 0) + c.omitted + length(refs) - length(selected)}
  end

  defp reasons(_, nil, c, _), do: Enum.uniq(c.reasons)

  defp reasons(check, b, c, comparable) do
    extra =
      cond do
        not comparable -> ["not_comparable"]
        check["test"] == "change_bp_lte" and b.value == 0 -> ["zero_baseline"]
        true -> []
      end

    Enum.uniq(b.reasons ++ c.reasons ++ extra)
  end

  defp status(_, nil, _, _, _), do: "inconclusive"

  defp status(%{"test" => test, "limit" => limit}, c, b, delta, reasons) do
    cond do
      violates_budget?(test, c, limit) -> "fail"
      reasons != [] -> "inconclusive"
      test == "delta_lte" and delta > limit -> "fail"
      test == "change_bp_lte" and 10_000 * delta > limit * b -> "fail"
      true -> "pass"
    end
  end

  defp violates_budget?("eq", c, limit), do: c != limit
  defp violates_budget?("lte", c, limit), do: c > limit
  defp violates_budget?("gte", c, limit), do: c < limit
  defp violates_budget?(_, _, _), do: false
end
