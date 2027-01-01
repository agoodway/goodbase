defmodule GoodBase.Runtime.Production.IncidentService.Examples do
  @moduledoc """
  One page of retained operation examples from every readable incident in the
  tenant's snapshot. Incidents are rule-selected, so the page is always a sample.
  Completion comes from the node clock and never widens the retained window.
  """

  alias GoodBase.Runtime.Production.IncidentService.{Cursor, Projection}

  @clock_tolerance_us 1_000_000

  @doc """
  Validate all rows before filtering any, then return the shown rows and reply.
  Rows must already be scoped to the tenant and to the page's sealed watermark.
  """
  @spec page([struct()], map(), map(), {DateTime.t(), DateTime.t()} | nil, map()) ::
          {[struct()], map()}
  def page(rows, filters, page, window, gaps) do
    %{"from" => from, "to" => to, "limit" => limit} = filters
    operation = {filters["operation"], String.to_integer(filters["revision"])}
    entries = Enum.map(rows, &entry/1)

    measured =
      Enum.filter(entries, fn entry ->
        entry.operation == operation and
          Map.get(filters, "build", entry.build) == entry.build and
          Map.get(filters, "outcome", entry.outcome) == entry.outcome
      end)

    unmeasured =
      for %{operation: nil, row: row} = entry <- entries,
          possible?(row, operation, gaps),
          overlaps?(row, window),
          do: entry

    matches =
      measured
      |> Enum.filter(&within?(&1.completed, window))
      |> Enum.sort_by(&key/1, :desc)

    below = Enum.filter(matches, &before?(&1, page.before))
    {shown, rest} = Enum.split(below, limit)
    set = Cursor.seal(page, Enum.map(matches, &key/1))
    {lost?, gained?} = drift(page, set, length(below))

    codes =
      for {true, code} <- [
            {true, "sampling"},
            {gaps.dropped?, "dropped"},
            {clipped?(from, window) or lost?, "expired"},
            {Enum.any?(measured ++ unmeasured, & &1.clock?), "clock_uncertainty"},
            {Enum.any?(unmeasured, &(&1.row.projection == "prod-v1")), "source_absent"},
            {gaps.incomplete? or gained? or
               Enum.any?(unmeasured, &(&1.row.projection != "prod-v1")), "incomplete"}
          ],
          do: code

    data = %{
      "requested" => interval({from, to}),
      "searchable" => interval(window),
      "examples" => Enum.map(shown, & &1.example)
    }

    reply = Projection.examples(data, codes, page.as_of, next(page, shown, length(rest), set))
    {Enum.map(shown, & &1.row), reply}
  end

  defp entry(row) do
    {example, gaps} = Projection.example(row)
    uncertain? = "clock_uncertainty" in gaps

    case example["operation"] do
      %{"status" => "complete", "build_id" => build, "completed_at" => at} = detail ->
        {:ok, completed, 0} = DateTime.from_iso8601(at)
        clock? = uncertain? or skewed?(row, completed)

        %{
          row: row,
          example: example,
          operation: {detail["name"], detail["revision"]},
          build: build,
          outcome: detail["outcome"],
          completed: completed,
          clock?: clock?
        }

      _ ->
        %{row: row, example: example, operation: nil, completed: nil, clock?: uncertain?}
    end
  end

  # The callback end is anchored to monotonic time, so a stepped wall clock
  # places the completion outside its own callback.
  defp skewed?(row, completed) do
    after_us = DateTime.diff(completed, row.triggered_at, :microsecond)

    DateTime.after?(completed, row.sealed_at) or after_us > @clock_tolerance_us or
      after_us < -row.evidence["duration_us"] - @clock_tolerance_us
  end

  @doc "Intersect the requested window with the retention policy at the page watermark."
  @spec searchable(map(), DateTime.t(), pos_integer()) :: {DateTime.t(), DateTime.t()} | nil
  def searchable(%{"from" => from, "to" => to}, as_of, retention_seconds) do
    floor = DateTime.add(as_of, -retention_seconds)
    start = Enum.max([from, floor], DateTime)
    if DateTime.before?(start, to), do: {start, to}
  end

  # Whether an incident without a measured operation could have run this one. Only
  # the policy that recorded it can rule that out, from the unit its action names.
  defp possible?(%{generation: g, action: action}, operation, %{generation: g, captures: known}) do
    case known do
      %{^action => found} -> found == operation
      _ -> operation not in Map.values(known)
    end
  end

  defp possible?(_, _, _), do: true

  defp clipped?(_, nil), do: true
  defp clipped?(from, {start, _}), do: DateTime.after?(start, from)

  defp within?(_, nil), do: false

  defp within?(at, {start, stop}),
    do: not DateTime.before?(at, start) and DateTime.before?(at, stop)

  # Without a completion time, the operation could have ended anywhere in the callback.
  defp overlaps?(_, nil), do: false

  defp overlaps?(row, {start, stop}) do
    duration = row.evidence["duration_us"]

    not DateTime.before?(row.triggered_at, start) and
      (is_nil(duration) or
         DateTime.before?(DateTime.add(row.triggered_at, -duration, :microsecond), stop))
  end

  defp key(entry), do: {DateTime.to_unix(entry.completed, :microsecond), entry.row.id}

  defp before?(_, nil), do: true
  defp before?(entry, {at, id}), do: key(entry) < {DateTime.to_unix(at, :microsecond), id}

  # Whether rows left or joined the matching set since the cursor was signed. The
  # counts on each side of the cursor give the direction. Equal counts with another
  # digest mean a replacement, which is both.
  defp drift(%{set: nil}, _, _), do: {false, false}
  defp drift(%{set: set}, set, _), do: {false, false}

  defp drift(page, {total, _}, below) do
    {signed, _} = page.set
    changes = [below - page.remaining, total - below - (signed - page.remaining)]
    replaced? = changes == [0, 0]
    {replaced? or Enum.any?(changes, &(&1 < 0)), replaced? or Enum.any?(changes, &(&1 > 0))}
  end

  defp next(_, _, 0, _), do: nil

  defp next(page, shown, remaining, set) do
    last = List.last(shown)
    Cursor.sign(page, last.completed, last.row.id, remaining, set)
  end

  defp interval(nil), do: nil
  defp interval({from, to}), do: [DateTime.to_iso8601(from), DateTime.to_iso8601(to)]
end
