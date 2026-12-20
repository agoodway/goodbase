defmodule GoodBase.Runtime.Diagnostics.Report.Coverage do
  @moduledoc false

  @doc "Summarize capture and analysis gaps while preserving which measurements they affect."
  def build(snapshot, body, unassigned, issues, equality) do
    revision = snapshot.revision
    capture = revision.cut.coverage
    metrics = Map.get(body, "metrics", %{})

    metric_gaps =
      for {name, fact} <- metrics, g <- fact["gaps"], do: gap(g["code"], name, g["lost"])

    scan =
      snapshot.scan_limit or :scan_limit in issues or :group_limit in issues or
        Enum.any?(metric_gaps, &(&1["code"] == "scan_limit"))

    gaps =
      Enum.uniq(
        metric_gaps ++
          source_gaps(capture, equality) ++
          analysis_gaps(
            body,
            issues,
            snapshot.scan_limit or :scan_limit in issues,
            revision.missing,
            unassigned
          )
      )

    %{
      "status" => status(capture, gaps),
      "examined" => snapshot.examined,
      "scan_limit" => scan,
      "unattributed_queries" => unassigned,
      "enabled" => Enum.map(capture.enabled, &Atom.to_string/1),
      "disabled" => Enum.map(capture.disabled, &Atom.to_string/1),
      "limitations" => Enum.map(capture.limitations, &Atom.to_string/1),
      "missing" =>
        if(revision.missing, do: Enum.map(Tuple.to_list(revision.missing), &Integer.to_string/1)),
      "gaps" => gaps
    }
  end

  defp status(%{enabled: enabled, state: state}, gaps) do
    cond do
      Enum.all?(enabled, &(&1 in [:equality, :domain])) -> "unavailable"
      gaps == [] and state == :covered -> "complete"
      true -> "partial"
    end
  end

  defp source_gaps(capture, equality) do
    losses =
      for loss <- capture.gaps do
        affects = Atom.to_string(loss.family)
        interval = if Map.has_key?(loss, :interval_us), do: Tuple.to_list(loss.interval_us)

        Map.merge(gap(Atom.to_string(loss.reason), affects, loss.count), %{
          "scope" => Atom.to_string(loss.scope),
          "impact" => Atom.to_string(loss.impact),
          "interval_us" => interval
        })
      end

    disabled =
      for family <- [:lv, :db, :render],
          family not in capture.enabled or family in capture.disabled,
          do: gap("capture_disabled", Atom.to_string(family))

    if equality and :equality in capture.enabled and :equality not in capture.disabled,
      do: losses ++ disabled,
      else: [gap("equality_denied", "db.repeat") | losses ++ disabled]
  end

  defp analysis_gaps(body, issues, scan, missing, unassigned) do
    adjacent = Enum.any?(Map.get(body, "renders", []), &(&1["relation"] == "adjacent"))
    missing_start = Enum.any?(Map.get(body, "invocations", []), & &1["missing_start"])

    gaps =
      for {true, code, field} <- [
            {scan, "scan_limit", "all"},
            {:group_limit in issues, "scan_limit", "db.repeat"},
            {:equality_denied in issues, "equality_denied", "db.repeat"},
            {not is_nil(missing), "evicted", "all"},
            {missing_start, "missing_start", "invocations"},
            {:ambiguous_attribution in issues or unassigned > 0, "ambiguous_attribution", "db"},
            {adjacent, "interaction_link_missing", "render_attribution"}
          ],
          do: gap(code, field)

    gaps ++ location_gaps(body, issues)
  end

  defp location_gaps(%{"focus" => focus, "owners" => owners}, issues) do
    codes = for row <- owners, code = row["source_gap"], do: code

    missing =
      if Map.has_key?(focus, "source"),
        do: [],
        else: [focus["source_gap"] || "source_unavailable"]

    for code <- missing ++ codes ++ issues, is_binary(code), uniq: true, do: gap(code, "source")
  end

  defp location_gaps(_, _), do: []

  defp gap(code, field, count \\ nil) do
    %{
      "code" => code,
      "scope" => "cut",
      "affects" => [field],
      "count" => count,
      "impact" => "unknown",
      "interval_us" => nil
    }
  end
end
