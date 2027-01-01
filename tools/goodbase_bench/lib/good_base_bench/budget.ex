defmodule GoodBaseBench.Budget do
  @moduledoc """
  Runtime evidence validation, and OTP-specific budgets for Runtime's handlers
  and writer and for the Observability collector's handler.
  """

  @inputs ~w(units_1 units_10 units_32)
  @handlers ~w(callback_start callback_stop operation_start operation_stop query)
  @net Enum.map(@handlers, &(&1 <> ".minus.control"))
  @scenarios @net ++ ~w(writer_commit writer_seal)
  @save_checks ~w(saves.incomplete saves.missing query.content state.carried events.lost breaker.closed)
  # One observed operation and `GoodBase.Features.Catalog.limit/0`.
  @collector_counts [1, 32]
  @collector_inputs for outcome <- ~w(valid_ok invalid_changeset),
                        count <- @collector_counts,
                        do: "#{outcome}.operations_#{count}"
  @collector ~w(collector_attached.minus.collector_bare collector_handle_event_only)

  @doc "Catalog sizes the collector set measures."
  def collector_counts, do: @collector_counts

  @doc "The collector set's inputs: each outcome at each catalog size."
  def collector_inputs, do: @collector_inputs

  def default_path, do: Path.expand("../../priv/budgets/runtime_handlers.json", __DIR__)

  @spec load(Path.t()) :: {:ok, map()} | {:error, [map()]}
  def load(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, budget} <- JSON.decode(bytes),
         true <- valid_budget?(budget) do
      {:ok, budget}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, [issue("budget.unreadable", path, "cannot be read: #{reason}")]}

      _ ->
        {:error, [issue("budget.invalid", path, "expected a complete Runtime handler budget")]}
    end
  end

  defp valid_budget?(%{
         "schema" => "gb.bench.runtime_handlers_budget.v3",
         "suite" => "instrumentation.sync",
         "profile" => "runtime",
         "inputs" => @inputs,
         "metric" => "reductions",
         "statistic" => "average",
         "otp" => otp,
         "tolerance_pct" => tolerance,
         "reductions_per_call" => costs,
         "collector" => %{"inputs" => @collector_inputs, "reductions_per_call" => collector}
       }) do
    is_binary(otp) and otp != "" and is_number(tolerance) and tolerance >= 0 and
      costs?(costs, @scenarios) and costs?(collector, @collector)
  end

  defp valid_budget?(_), do: false

  defp costs?(costs, scenarios) do
    is_map(costs) and Enum.sort(Map.keys(costs)) == scenarios and
      Enum.all?(Map.values(costs), &(is_number(&1) and &1 > 0))
  end

  @doc "Requires complete Runtime evidence without applying OTP or cost limits."
  @spec validate(map()) :: :ok | {:error, String.t()}
  def validate(run) do
    case evidence(run) do
      {_, []} -> :ok
      {_, [failure | _]} -> {:error, "#{failure["field"]}: #{failure["reason"]}"}
    end
  end

  # `required` adds `{id, scope}` checks and `{scenario, input, metric, statistic}`
  # points that another set must contribute.
  defp evidence(run, required \\ []) do
    checks = run["checks"] || []
    counts = Enum.frequencies_by(checks, &{&1["id"], &1["scope"]})

    points =
      Enum.group_by(
        run["measurements"] || [],
        &{&1["scenario"], &1["input"], &1["metric"], &1["statistic"]}
      )

    averages =
      for {{s, i, m, "average"}, [%{"value" => v}]} <- points,
          is_number(v),
          into: %{},
          do: {{s, i, m}, v}

    missing =
      for {id, scope} <- required_checks() ++ for({_, _} = check <- required, do: check),
          not Map.has_key?(counts, {id, scope}),
          do: issue("check.missing", id, "missing check for #{scope}")

    unmeasured =
      for {_, _, _, _} = key <- required,
          not Map.has_key?(points, key),
          do: issue("point.missing", Enum.join(Tuple.to_list(key), "/"), "missing measurement")

    failed =
      for c <- checks,
          c["status"] != "pass",
          do: issue("check.fail", c["id"], "check failed for #{c["scope"]}")

    duplicates =
      for {key, count} <- counts,
          count > 1,
          do: issue("check.duplicate", inspect(key), "duplicate check")

    repeated =
      for {key, [_, _ | _]} <- points,
          do: issue("point.duplicate", inspect(key), "duplicate measurement")

    absent =
      for scenario <- @scenarios,
          input <- @inputs,
          metric <- ~w(reductions allocation),
          metric == "reductions" or scenario in @net,
          not Map.has_key?(averages, {scenario, input, metric}),
          do: issue("point.missing", "#{scenario}/#{input}/#{metric}", "missing numeric average")

    profile =
      if run["profile"] in ~w(runtime runtime.smoke),
        do: [],
        else: [issue("run.profile", "profile", "expected runtime or runtime.smoke")]

    {averages, profile ++ missing ++ unmeasured ++ failed ++ duplicates ++ repeated ++ absent}
  end

  defp required_checks do
    groups =
      for target <- ["control", "writer" | @handlers], input <- @inputs do
        scope = target <> "/" <> input
        setup = if target == "writer", do: [], else: [{"setup.equal", scope}]
        setup ++ save_checks(scope)
      end

    [{"goodbase.not_started", "runtime"}, {"build.id", "runtime"} | List.flatten(groups)]
  end

  def save_checks(scope) do
    Enum.map(@save_checks, &{&1, scope}) ++
      [
        {"handlers.exact", scope <> "/before"},
        {"handlers.exact", scope <> "/after"},
        {"handlers.none", scope <> "/stopped"}
      ]
  end

  @doc """
  Applies the budget. `required` names the collector set's evidence, which the
  caller knows, as checks and points that must also be present.
  """
  @spec check(map(), map(), list()) :: map()
  def check(run, budget, required \\ []) do
    {values, failures} = evidence(run, required)
    tolerance = budget["tolerance_pct"]
    [first | larger] = @inputs

    reductions =
      for scenario <- @scenarios, input <- @inputs do
        row(
          values,
          {scenario, input, "reductions"},
          budget["reductions_per_call"][scenario],
          tolerance
        )
      end

    allocations =
      for scenario <- @net, input <- larger do
        row(
          values,
          {scenario, input, "allocation"},
          values[{scenario, first, "allocation"}],
          tolerance
        )
      end

    # One baseline for every catalog size, so a cost that grows with it shows.
    collector =
      for scenario <- @collector, input <- @collector_inputs do
        row(
          values,
          {scenario, input, "reductions"},
          budget["collector"]["reductions_per_call"][scenario],
          tolerance
        )
      end

    rows = reductions ++ allocations ++ collector

    absent =
      for r <- collector,
          r["status"] == "missing",
          do: issue("point.missing", "#{r["scenario"]}/#{r["input"]}", "missing numeric average")

    over =
      for r <- rows, r["status"] == "over" do
        issue(
          "budget.exceeded",
          "#{r["scenario"]}/#{r["input"]}/#{r["metric"]}",
          "measured #{r["measured"]} against a baseline of #{r["baseline"]}, over the limit of #{r["limit"]}"
        )
      end

    otp = get_in(run, ["environment", "otp"])

    mismatch =
      if major(otp) == major(budget["otp"]),
        do: [],
        else: [
          issue(
            "run.otp",
            "environment: otp",
            "got #{inspect(otp)}, budget measured on OTP #{budget["otp"]}"
          )
        ]

    failures = failures ++ absent ++ mismatch ++ over

    %{
      "verdict" => if(failures == [], do: "pass", else: "fail"),
      "exit_code" => if(failures == [], do: 0, else: 1),
      "budget_revision" => budget["revision"],
      "tolerance_pct" => tolerance,
      "points" => rows,
      "failures" => failures
    }
  end

  defp major(version) when is_binary(version), do: version |> String.split(".") |> hd()
  defp major(_), do: nil

  defp row(values, {scenario, input, metric} = key, baseline, tolerance) do
    measured = values[key]
    limit = baseline && baseline * (1 + tolerance / 100)

    %{
      "scenario" => scenario,
      "input" => input,
      "metric" => metric,
      "baseline" => baseline,
      "limit" => limit,
      "measured" => measured,
      "delta_pct" =>
        if(measured && baseline && baseline != 0, do: (measured - baseline) / baseline * 100),
      "status" =>
        cond do
          is_nil(measured) or is_nil(limit) -> "missing"
          measured > limit -> "over"
          true -> "pass"
        end
    }
  end

  defp issue(code, field, reason), do: %{"code" => code, "field" => field, "reason" => reason}
end
