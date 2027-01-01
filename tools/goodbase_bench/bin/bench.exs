Code.require_file("../lib/good_base_bench/result.ex", __DIR__)
Code.require_file("../lib/good_base_bench/budget.ex", __DIR__)

defmodule Bench do
  alias GoodBaseBench.{Budget, Result}
  @root Path.expand("../../..", __DIR__)
  @lib Path.expand("../_build/dev/lib", __DIR__)
  @worker Path.expand("../workers/benchee/sync.exs", __DIR__)
  @usage """
  just bench setup
  just bench [core|collector|all|runtime|runtime_sparse] [--full] [--out FILE]
  just bench check [--out FILE]
  just bench compare BASE.json CANDIDATE.json
  """

  def main([help]) when help in ["help", "--help"], do: IO.puts(@usage)

  def main(["compare", a, b]) do
    with {:ok, base} <- Result.read(Path.expand(a, @root)),
         {:ok, candidate} <- Result.read(Path.expand(b, @root)),
         :ok <- complete(base),
         :ok <- complete(candidate),
         {:ok, rows} <- Result.compare(base, candidate) do
      for r <- rows do
        pct = if r["percent"], do: "#{Float.round(r["percent"], 2)}%", else: "n/a"

        IO.puts(
          "#{label(r)}: #{r["baseline"]} -> #{r["candidate"]} (#{r["absolute_delta"]} #{r["unit"]}, #{pct})"
        )
      end
    else
      {:error, message} -> stop(2, message)
    end
  end

  def main(args) do
    {opts, names, bad} = OptionParser.parse(args, strict: [full: :boolean, out: :string])
    if bad != [] or length(names) > 1, do: stop(2, @usage)
    name = List.first(names, "core")
    check? = name == "check"
    set = if check?, do: "runtime", else: name

    if set not in ~w(core collector all runtime runtime_sparse) or
         (check? and opts[:full] == true),
       do: stop(2, @usage)

    mode = if opts[:full], do: "full", else: "smoke"
    out = if opts[:out], do: Path.expand(opts[:out], @root), else: default_path(set)
    if File.exists?(out), do: stop(2, "Output already exists: #{out}")
    unless File.dir?(Path.join(@lib, "benchee/ebin")), do: stop(2, "Run just bench setup first")
    File.mkdir_p!(Path.dirname(out))
    run = if check?, do: measure("check", mode), else: measure(set, mode)

    run =
      if check? do
        report =
          case Budget.load(Budget.default_path()) do
            {:ok, budget} ->
              Budget.check(run, budget, required("collector"))

            {:error, errors} ->
              %{"verdict" => "error", "exit_code" => 4, "failures" => errors, "points" => []}
          end

        Map.put(run, "budget", report)
      else
        run
      end

    case Result.write(out, run) do
      :ok -> IO.puts("#{run["profile"]}: #{out}")
      {:error, reason} -> stop(4, reason)
    end

    if report = run["budget"] do
      for failure <- report["failures"],
          do: IO.puts(:stderr, "#{failure["field"]}: #{failure["reason"]}")

      IO.puts("Runtime budget: #{report["verdict"]} (#{length(report["points"])} limits)")
      System.halt(report["exit_code"])
    end

    case complete(run) do
      :ok -> :ok
      {:error, reason} -> stop(1, reason)
    end

    for r <- run["measurements"],
        r["statistic"] in ~w(average p50) and r["metric"] != "throughput" do
      IO.puts("#{label(r)}: #{Float.round(r["value"] / 1, 3)} #{r["unit"]}")
    end
  end

  defp complete(%{"profile" => profile} = run) when profile in ~w(runtime runtime.smoke),
    do: Budget.validate(run)

  defp complete(run) do
    profile = String.replace_suffix(run["profile"], ".smoke", "")
    checks = for c <- run["checks"], do: {c["id"], c["scope"]}

    points =
      for p <- run["measurements"], do: {p["scenario"], p["input"], p["metric"], p["statistic"]}

    case Enum.find(run["checks"], &(&1["status"] != "pass")) do
      nil ->
        case required(profile) -- (checks ++ points) do
          [] -> :ok
          [missing | _] -> {:error, "missing #{profile} evidence: #{inspect(missing)}"}
        end

      check ->
        {:error, "#{check["id"]} failed for #{check["scope"]}"}
    end
  end

  defp required("all"), do: required("core") ++ required("collector")

  defp required("core") do
    [
      {"handlers.none", "core/before"},
      {"handlers.none", "core/after"}
      | synchronous(
          "core",
          ~w(core_unattached control_bare placebo_bare),
          ~w(core_unattached.minus.control_bare core_unattached.minus.placebo_bare)
        )
    ]
  end

  defp required("collector") do
    measured = for count <- Budget.collector_counts(), do: "measured/operations_#{count}"

    checks =
      for scope <- ["recording" | measured],
          check <- [
            {"handlers.exact", scope <> "/before"},
            {"handlers.exact", scope <> "/after"},
            {"observations.lost", scope},
            {"collector.released", scope}
          ],
          do: check

    observed =
      for scope <- measured,
          check <- [
            {"catalog.observed", scope},
            {"observations.missing", scope <> "/success"},
            {"observations.missing", scope <> "/invalid"}
          ],
          do: check

    [{"result.unchanged", "recording"}, {"observations.recorded", "recording"}] ++
      observed ++
      checks ++
      synchronous(
        "collector",
        ~w(collector_attached collector_bare collector_handle_event_only),
        ~w(collector_attached.minus.collector_bare),
        Budget.collector_inputs()
      )
  end

  defp required("runtime_sparse") do
    names = ~w(callback_start_sparse callback_start_warm)

    checks =
      for name <- names, id <- ~w(starts.accepted refills.balanced idle.short), do: {id, name}

    points =
      for name <- names,
          {metric, stats} <- [
            {"latency", ~w(p50 p95 p99)},
            {"idle_before_start", ~w(p50 p95 p99)},
            {"attempts", ~w(attempted accepted rejected)},
            {"over_root_limit", ~w(count share)}
          ],
          stat <- stats,
          do: {name, "invitation_save", metric, stat}

    checks ++ points ++ Budget.save_checks("runtime_sparse") ++ boundary("runtime_sparse")
  end

  defp boundary(scope), do: [{"goodbase.not_started", scope}, {"build.id", scope}]

  defp synchronous(scope, names, deltas, inputs \\ ~w(valid_ok invalid_changeset)) do
    checks = for name <- names, input <- inputs, do: {"result.unchanged", name <> "/" <> input}
    throughput = for name <- names, input <- inputs, do: {name, input, "throughput", "average"}

    points =
      for name <- names ++ deltas,
          input <- inputs,
          metric <- ~w(latency allocation reductions),
          stat <- ~w(average p50 p95 p99),
          do: {name, input, metric, stat}

    boundary(scope) ++ checks ++ throughput ++ points
  end

  defp measure("all", mode) do
    core = combine(measure("core", mode), measure("collector", mode))
    %{core | "profile" => String.replace_prefix(core["profile"], "core", "all")}
  end

  # The Runtime run, with the collector's evidence for its part of the budget.
  defp measure("check", mode), do: combine(measure("runtime", mode), measure("collector", mode))

  defp measure(set, mode) do
    extra =
      case set do
        "core" -> ""
        "collector" -> ",goodbase_observability"
        _ -> ",goodbase_runtime"
      end

    path =
      Path.join(
        System.tmp_dir!(),
        "bench-#{Base.url_encode64(:crypto.strong_rand_bytes(16))}.json"
      )

    timeout =
      System.find_executable("gtimeout") || System.find_executable("timeout") ||
        raise("Install coreutils for the benchmark worker timeout")

    deadline = if mode == "smoke", do: "300", else: "900"

    args = [
      "--kill-after=10",
      deadline,
      "mix",
      "run",
      "--no-start",
      @worker,
      set,
      mode,
      @lib,
      path
    ]

    try do
      {_, status} =
        System.cmd(timeout, args,
          cd: Path.join(@root, "app"),
          into: IO.stream(),
          env: [
            {"MIX_ENV", "test"},
            {"GOODBASE_BUILD_ID", "build-42"},
            {"GOODBASE_EXCLUDE_APPS", nil},
            {"GOODBASE_APPS", "goodbase,goodbase_web" <> extra}
          ]
        )

      if status == 124, do: raise("#{set} worker timed out after #{deadline}s")
      if status != 0, do: raise("#{set} worker exited #{status}")
      {:ok, run} = Result.read(path)
      run
    after
      File.rm(path)
    end
  end

  defp combine(first, second) do
    unless Map.take(first, ~w(revision environment)) ==
             Map.take(second, ~w(revision environment)),
           do: raise("worker environments differ")

    %{
      first
      | "checks" => first["checks"] ++ second["checks"],
        "measurements" => first["measurements"] ++ second["measurements"]
    }
  end

  defp default_path(set) do
    dir = System.get_env("XDG_STATE_HOME", Path.expand("~/.local/state"))
    Path.join([dir, "goodbase-bench", "runs", "#{set}-#{System.system_time(:microsecond)}.json"])
  end

  defp label(r), do: Enum.map_join(~w(scenario input metric statistic), "/", &r[&1])

  defp stop(code, message) do
    IO.puts(:stderr, message)
    System.halt(code)
  end
end

try do
  Bench.main(System.argv())
rescue
  e ->
    IO.puts(:stderr, Exception.message(e))
    System.halt(4)
end
