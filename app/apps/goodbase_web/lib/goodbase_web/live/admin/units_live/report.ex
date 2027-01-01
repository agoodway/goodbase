defmodule GoodBaseWeb.Admin.UnitsLive.Report do
  @moduledoc """
  Answers the units pages' two questions separately, and never as one verdict.

  Tests: the deployed commit's results from `GoodBase.Features.Results`. A
  commit without results gives every outcome a neutral mark, and a partial
  run never counts as a full one.

  Production: counts from `GoodBase.Features.counts/2` for each unit's first
  operation, the one its tests check. Completeness comes from each bucket's
  coverage and the minutes nobody recorded, so an incomplete window gives
  minimums. Faults (`failed`, `unknown`, `exception`) never ask for a test;
  any other outcome production records but the unit doesn't declare shows
  as not tested, unless a unit sharing the operation declares it.
  """

  alias GoodBase.Features.{Catalog, Results}

  @faults [:failed, :unknown, :exception]
  @shipped %{passed: :plugin_passed, failed: :plugin_failed, skipped: :plugin_skipped}
  @outcomes Catalog.outcomes() ++ @faults
  # Key, minutes, bucket seconds, label. A day is the most counts may read.
  @windows [
    {"60m", 60, 60, "last 60 minutes"},
    {"6h", 360, 900, "last 6 hours"},
    {"24h", 1440, 3600, "last 24 hours"}
  ]

  @type window :: %{
          key: String.t(),
          label: String.t(),
          minutes: pos_integer(),
          from: DateTime.t(),
          to: DateTime.t(),
          bucket_seconds: pos_integer()
        }

  @doc "The windows a page may show, as `{key, label}`, shortest first."
  def windows, do: Enum.map(@windows, fn {key, _, _, label} -> {key, label} end)

  @doc """
  The window ending at the last minute that has settled: a minute appears
  about one full minute after it closes. An unknown key gives the default.
  """
  @spec window(String.t() | nil, DateTime.t()) :: window()
  def window(key, now \\ DateTime.utc_now()) do
    {key, minutes, seconds, label} =
      Enum.find(@windows, hd(@windows), &(elem(&1, 0) == key))

    to = DateTime.add(%{now | second: 0, microsecond: {0, 0}}, -60)

    %{
      key: key,
      label: label,
      minutes: minutes,
      from: DateTime.add(to, -minutes * 60),
      to: to,
      bucket_seconds: seconds
    }
  end

  @doc "Every outcome's display label."
  def label(outcome), do: outcome |> Atom.to_string() |> String.capitalize()

  @doc "Whether an outcome is a fault."
  def fault?(outcome), do: outcome in @faults

  @doc """
  One operation's counts summed over the window. Coverage is `:complete`
  only when every settled minute was recorded and every bucket is complete,
  `:unknown` when any bucket is unknown, else `:partial`. `state` is
  `:not_recorded` when no minute was recorded at all.
  """
  def production(%{buckets: buckets, p95_us: p95, minutes: minutes}, window) do
    totals =
      Enum.reduce(buckets, %{}, fn bucket, acc ->
        Map.merge(acc, bucket.outcomes, fn _, a, b -> a + b end)
      end)

    missing = minutes.not_recorded + minutes.no_collector
    coverages = MapSet.new(buckets, & &1.coverage)

    coverage =
      cond do
        :unknown in coverages -> :unknown
        missing > 0 or :partial in coverages -> :partial
        true -> :complete
      end

    %{
      state: if(minutes.recorded == 0, do: :not_recorded, else: :recorded),
      totals: totals,
      attempts: totals |> Map.values() |> Enum.sum(),
      faults: totals |> Map.take(@faults) |> Map.values() |> Enum.sum(),
      coverage: coverage,
      minutes: minutes,
      settled: minutes.recorded + missing,
      missing: missing,
      p95_us: p95,
      first_fault: first_fault(buckets),
      builds: builds(buckets),
      points: points(buckets, window)
    }
  end

  defp first_fault(buckets) do
    Enum.find_value(buckets, fn bucket ->
      if faults(bucket) > 0, do: %{at: bucket.at, build_id: bucket.build_id}
    end)
  end

  defp faults(bucket), do: bucket.outcomes |> Map.take(@faults) |> Map.values() |> Enum.sum()

  defp attempts(bucket), do: bucket.outcomes |> Map.values() |> Enum.sum()

  # One row per build, in the order the builds first appear.
  defp builds(buckets) do
    buckets
    |> Enum.group_by(& &1.build_id)
    |> Enum.map(fn {build, list} ->
      %{
        build_id: build,
        first_at: Enum.min_by(list, &DateTime.to_unix(&1.at)).at,
        last_at: Enum.max_by(list, &DateTime.to_unix(&1.at)).at,
        attempts: list |> Enum.map(&attempts/1) |> Enum.sum(),
        faults: list |> Enum.map(&faults/1) |> Enum.sum(),
        first_fault_at: Enum.find_value(list, &(faults(&1) > 0 && &1.at))
      }
    end)
    |> Enum.sort_by(&DateTime.to_unix(&1.first_at))
  end

  # Faults per interval across the whole window, an interval nobody recorded as zero.
  defp points(buckets, window) do
    by_at =
      Enum.reduce(buckets, %{}, fn bucket, acc ->
        Map.update(acc, DateTime.to_unix(bucket.at), faults(bucket), &(&1 + faults(bucket)))
      end)

    first = DateTime.to_unix(window.from)
    count = div(window.minutes * 60, window.bucket_seconds)

    for i <- 0..(count - 1) do
      at = first + i * window.bucket_seconds
      %{label: time(DateTime.from_unix!(at)), value: Map.get(by_at, at, 0)}
    end
  end

  @doc """
  The unit's outcome rows: declared outcomes, then other outcomes production
  recorded, then recorded faults. `test` is the result's status,
  `:no_results` without a run, `:undeclared` or `:fault`. A result the
  unit's plugin shipped is `:plugin_passed`, `:plugin_failed` or
  `:plugin_skipped`, and an outcome of a plugin's unit that nobody tested
  is `:plugin_none`, because only the plugin can fix it.

  Production counts belong to the operation, so an undeclared outcome that a
  unit in `sharing` declares is `:shared`: its calls may all be that unit's,
  and this one owes no test for it. Such a row names the unit in `declared_by`.
  """
  def rows(unit, run, production, sharing) do
    totals = if production, do: production.totals, else: %{}
    seen = for outcome <- @outcomes, Map.get(totals, outcome, 0) > 0, do: outcome
    plugin? = plugin?(unit, run)

    declared =
      for outcome <- Catalog.outcomes(), Map.has_key?(unit.outcomes, outcome), do: outcome

    undeclared = Enum.reject(seen, &(&1 in declared or fault?(&1)))

    Enum.map(declared ++ undeclared ++ Enum.filter(seen, &fault?/1), fn outcome ->
      result = run && Results.outcome(run, unit.id, outcome)
      other = outcome in undeclared && Enum.find(sharing, &Map.has_key?(&1.outcomes, outcome))

      %{
        outcome: outcome,
        must: Map.get(unit.outcomes, outcome),
        test: if(other, do: :shared, else: test(outcome, outcome in declared, result, plugin?)),
        declared_by: other && other.name,
        result: result,
        count: Map.get(totals, outcome, 0)
      }
    end)
  end

  @doc "The other units with the same first operation, whose calls production counts together."
  def sharing(catalog, %{id: id, operations: [key | _]}),
    do: for(%{operations: [^key | _]} = unit <- catalog.units, unit.id != id, do: unit)

  @doc """
  What the run says about the shipped results of the plugin that declares
  the unit, or nil for the host's units, without a run, or when the plugin
  wasn't installed when the tests ran.
  """
  def shipped(%{plugin: nil}, _run), do: nil
  def shipped(unit, run), do: Results.plugin(run, unit.plugin)

  # A plugin that is an app of the tested umbrella has this checkout's tests
  # as its own, so its gaps are this checkout's.
  defp plugin?(%{plugin: nil}, _run), do: false
  defp plugin?(unit, run), do: not match?(%{state: :in_umbrella}, shipped(unit, run))

  defp test(outcome, declared?, result, plugin?) do
    cond do
      fault?(outcome) -> :fault
      not declared? -> :undeclared
      is_nil(result) -> :no_results
      result.plugin != nil -> Map.get(@shipped, result.status, result.status)
      plugin? and result.status == :no_test -> :plugin_none
      true -> result.status
    end
  end

  @doc "Outcomes no row shows, so production recorded none of them."
  def unseen(rows), do: @outcomes -- Enum.map(rows, & &1.outcome)

  @doc """
  How the deployed commit's tests stand for one unit: `%{kind: kind, tested:
  n, own: n, by_plugin: n, failed: n, gaps: n, total: n}`. `kind` is `:none`
  without a run, then `:failed`, `:gaps` (this checkout's to fix) or
  `:partial`. `:passed` means this checkout's own tests passed every
  outcome. Otherwise a plugin's unit is `:plugin` when some outcome passed
  and `:plugin_none` when none did.
  """
  def tested(rows, run) do
    rows = Enum.reject(rows, &(&1.test in [:fault, :shared]))
    own = Enum.count(rows, &(&1.test == :passed))
    by_plugin = Enum.count(rows, &(&1.test == :plugin_passed))
    tested = own + by_plugin
    failed = Enum.count(rows, &(&1.test in [:failed, :plugin_failed]))
    gaps = Enum.count(rows, &(&1.test in [:no_test, :skipped, :undeclared]))
    plugin_gaps = Enum.count(rows, &(&1.test in [:plugin_skipped, :plugin_none]))

    counts = %{
      tested: tested,
      own: own,
      by_plugin: by_plugin,
      failed: failed,
      gaps: gaps,
      total: length(rows)
    }

    Map.put(counts, :kind, kind(counts, plugin_gaps, run))
  end

  defp kind(_t, _plugin_gaps, nil), do: :none
  defp kind(%{failed: failed}, _plugin_gaps, _run) when failed > 0, do: :failed
  defp kind(%{gaps: gaps}, _plugin_gaps, _run) when gaps > 0, do: :gaps

  defp kind(t, plugin_gaps, run) do
    cond do
      run.partial and t.tested < t.total -> :partial
      t.by_plugin == 0 and plugin_gaps == 0 -> :passed
      t.tested == 0 -> :plugin_none
      true -> :plugin
    end
  end

  @doc "The most queries a passing test of the unit made, with its budget."
  def queries(rows) do
    rows
    |> Enum.filter(&(&1.test == :passed and is_integer(&1.result.queries)))
    |> Enum.max_by(& &1.result.queries, fn -> nil end)
    |> case do
      nil -> nil
      row -> Map.take(row.result, [:queries, :budget])
    end
  end

  @doc "A count as the page writes it: a minimum when coverage is incomplete."
  def count(_n, nil), do: "—"
  def count(n, %{coverage: :complete}), do: number(n)
  def count(0, _production), do: "None recorded"
  def count(n, %{coverage: :partial}), do: "At least #{number(n)}"
  def count(n, %{coverage: :unknown}), do: "About #{number(n)}"

  @doc "A count of outcomes, singular for one."
  def outcomes(1), do: "1 outcome"
  def outcomes(n), do: "#{n} outcomes"

  @doc "A number with thousands separators."
  def number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @doc "A p95 in microseconds as an upper bound."
  def p95(nil), do: "No timed calls"
  def p95(:overflow), do: "Above the top bucket"
  def p95(us) when us < 1_000, do: "≤ #{us} µs"
  def p95(us) when us < 1_000_000, do: "≤ #{trim(us / 1_000)} ms"
  def p95(us), do: "≤ #{trim(us / 1_000_000)} s"

  defp trim(x),
    do: x |> Float.round(1) |> :erlang.float_to_binary(decimals: 1) |> String.trim_trailing(".0")

  @doc "A time as `HH:MM`, in UTC."
  def time(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")

  @doc "A time as `YYYY-MM-DD HH:MM UTC`."
  def timestamp(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  @doc """
  An interval of the window: its minute, or its start and end when buckets
  are longer than a minute. `during/2` says it in a sentence.
  """
  def span(at, %{bucket_seconds: 60}), do: timestamp(at)

  def span(at, %{bucket_seconds: seconds}),
    do: Calendar.strftime(at, "%Y-%m-%d %H:%M to ") <> time(DateTime.add(at, seconds)) <> " UTC"

  def during(at, %{bucket_seconds: 60} = window), do: "at " <> span(at, window)
  def during(at, window), do: "between " <> String.replace(span(at, window), " to ", " and ")

  @doc "A commit's short form."
  def short(commit), do: String.slice(commit, 0, 7)

  @doc "Labels joined as prose: \"Failed, rejected and exception\"."
  def join([]), do: ""
  def join([one]), do: one
  def join(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  @doc "Outcome labels as prose, the first capitalized."
  def outcomes_sentence(outcomes) do
    outcomes
    |> Enum.map(&Atom.to_string/1)
    |> join()
    |> String.capitalize()
  end
end
