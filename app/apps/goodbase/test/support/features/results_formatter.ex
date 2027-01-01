defmodule GoodBase.Features.ResultsFormatter do
  @moduledoc """
  An ExUnit formatter that records each test tagged with a unit and outcome
  as passed, failed or not run, through `GoodBase.Features.Results`.
  `config/test.exs` adds it to every suite. A run with its own
  `--formatter` list records nothing unless it lists this one too.

  A test that passed without calling `GoodBase.Features.Testing.run_unit/3`
  is recorded as failed, because nothing checked its operation. Skipped and
  excluded tests are `not_run`. An outcome no test is tagged with has no
  result at all.

  The umbrella runs each app's tests as a separate suite in one VM, so the
  formatter keeps every suite's results for the run and writes them all
  after each suite. The run is full once every active umbrella app's test
  files ran with no filter such as a path, `--only`, `--failed` or
  `--max-failures`. Until then it is partial, which never replaces a full
  run. The file lists the apps whose suites ran in full.
  `Mix.Tasks.Goodbase.Units.target/0` picks the directory and commit, which
  are the umbrella's, also for a plugin copied into its `apps/`.

  Each run also adds the results that installed plugins ship, while their
  fingerprint matches the installed code, and says for each plugin whether
  they matched. See `GoodBase.Features.PluginResults`. This checkout's own
  result for an outcome replaces the plugin's.

  Each suite starts by publishing the catalog its configuration builds.
  A test that publishes its own catalog restores it with
  `GoodBase.Features.publish!/0`, which, in a suite that sets host plugins
  aside, leaves a catalog without them for the suites after it, such as a
  product app's whose tests are tagged with a plugin's unit. Plugins are
  read in each suite, so a suite that sets them aside hides none.
  """

  use GenServer

  alias GoodBase.Features
  alias GoodBase.Features.{Catalog, PluginResults, Results}
  alias Mix.Tasks.Goodbase.Units

  @table __MODULE__

  @doc "Records the query count and budget of the current test's `run_unit/3` call."
  @spec record(map(), non_neg_integer(), non_neg_integer() | nil) :: :ok
  def record(%{module: module, test: test}, queries, budget) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.insert(@table, {{module, test}, queries, budget})

    :ok
  end

  def record(_ctx, _queries, _budget), do: :ok

  # ExUnit passes its configuration. Tests pass `{__MODULE__, overrides}` for
  # the run key, target, app, expected apps, expected and loaded test files,
  # and the plugins' shipped results.
  @impl true
  def init(opts) do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

    o = Keyword.get(opts, __MODULE__, [])

    # ExUnit runs no test until init/1 returns, but only casts
    # :suite_started, so a test could run before that is handled.
    Keyword.get(o, :publish, &publish/0).()
    {plugins, results} = Keyword.get(o, :shipped, &shipped/0).()
    by_plugin = Enum.group_by(results, & &1.plugin)

    {:ok,
     %{
       run: Keyword.get(o, :run, {__MODULE__, :run}),
       target: Keyword.get_lazy(o, :target, fn -> &Units.target/0 end),
       app: Keyword.get_lazy(o, :app, &app/0),
       expected_apps: Keyword.get_lazy(o, :expected_apps, fn -> &expected_apps/0 end),
       expected_files: Keyword.get_lazy(o, :expected_files, fn -> &expected_files/0 end),
       loaded_files: Keyword.get(o, :loaded_files, &Code.required_files/0),
       plugins: Map.new(plugins, &{&1.id, {&1, Map.get(by_plugin, &1.id, [])}}),
       results: [],
       unchecked: [],
       filtered?: false
     }}
  end

  @impl true
  def handle_cast({:suite_started, opts}, state) do
    filtered? =
      opts[:only_test_ids] != nil or :test in List.wrap(opts[:exclude]) or
        opts[:repeat_until_failure] not in [nil, 0]

    {:noreply, %{state | filtered?: filtered?}}
  end

  def handle_cast({:test_finished, %ExUnit.Test{} = test}, state) do
    case result(test) do
      nil ->
        {:noreply, state}

      %{status: :failed, queries: nil} = result when test.state == nil ->
        where = "#{Path.relative_to_cwd(test.tags[:file] || "")}:#{test.tags[:line]}"

        {:noreply,
         %{state | results: [result | state.results], unchecked: [where | state.unchecked]}}

      result ->
        {:noreply, %{state | results: [result | state.results]}}
    end
  end

  def handle_cast(:max_failures_reached, state), do: {:noreply, %{state | filtered?: true}}

  def handle_cast({:suite_finished, _times}, state) do
    finish(state)
    {:noreply, state}
  catch
    kind, reason ->
      IO.puts(:stderr, "Unit results not written: " <> Exception.format_banner(kind, reason))
      {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp result(%ExUnit.Test{tags: %{unit: unit, outcome: outcome}} = test)
       when is_binary(unit) and is_atom(outcome) do
    if outcome in Catalog.outcomes() do
      {queries, budget} =
        case :ets.take(@table, {test.module, test.name}) do
          [{_, queries, budget}] -> {queries, budget}
          [] -> {nil, nil}
        end

      %{
        unit: unit,
        outcome: outcome,
        status: status(test, queries),
        queries: queries,
        budget: budget
      }
    end
  end

  defp result(_test), do: nil

  defp status(%ExUnit.Test{state: nil}, nil), do: :failed
  defp status(%ExUnit.Test{state: nil}, _queries), do: :passed
  defp status(%ExUnit.Test{state: {kind, _}}, _) when kind in [:skipped, :excluded], do: :not_run
  defp status(_test, _queries), do: :failed

  defp finish(state) do
    for where <- Enum.reverse(state.unchecked),
        do:
          IO.puts(
            :stderr,
            "#{where}: tagged with a unit and outcome but never called run_unit, so it counts as failed. Run the call in run_unit(ctx, fun), or remove the tags"
          )

    complete? =
      state.app != nil and not state.filtered? and
        MapSet.subset?(state.expected_files.(), MapSet.new(state.loaded_files.()))

    run =
      :persistent_term.get(state.run, nil) ||
        %{
          target: state.target.(),
          run_at: DateTime.utc_now(),
          apps: MapSet.new(),
          incomplete?: false,
          results: [],
          plugins: %{},
          written?: false
        }

    run = %{
      run
      | apps: if(complete?, do: MapSet.put(run.apps, state.app), else: run.apps),
        incomplete?: run.incomplete? or not complete?,
        results: run.results ++ state.results,
        plugins: Map.merge(run.plugins, state.plugins)
    }

    partial? = run.incomplete? or not MapSet.subset?(state.expected_apps.(), run.apps)
    write(run, partial?)
    :persistent_term.put(state.run, %{run | written?: true})
  end

  defp write(%{target: {:error, reason}} = run, _partial?) do
    unless run.written?, do: IO.puts("Unit results not written: #{reason}")
  end

  defp write(%{target: {:ok, target}} = run, partial?) do
    # A new run on uncommitted code replaces the last one there, full or partial.
    if target.uncommitted? and not run.written? do
      for name <- [target.commit <> ".json", target.commit <> ".partial.json"],
          do: File.rm(Path.join(target.dir, name))
    end

    plugins = run.plugins |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.sort_by(& &1.id)
    shipped = run.plugins |> Map.values() |> Enum.flat_map(&elem(&1, 1))

    path =
      Results.write!(target.dir, %{
        commit: target.commit,
        run_at: run.run_at,
        partial: partial?,
        apps: MapSet.to_list(run.apps),
        plugins: plugins,
        results: run.results ++ shipped
      })

    from_plugins = if shipped == [], do: "", else: ", #{length(shipped)} results from plugins"

    IO.puts(
      "Unit results: #{length(run.results)} tagged tests#{from_plugins}, #{if partial?, do: "partial", else: "full"} run, in #{path}"
    )
  end

  defp shipped, do: PluginResults.shipped(Features.catalog(), Units.root())

  defp publish do
    Features.publish!()
  catch
    kind, reason ->
      IO.puts(:stderr, "Feature catalog not rebuilt: " <> Exception.format_banner(kind, reason))
  end

  defp expected_files do
    root = Path.dirname(Mix.Project.project_file())

    for path <- Mix.Project.config()[:test_paths] || ["test"],
        file <- Path.wildcard(Path.join([root, path, "**", "*_test.exs"])),
        into: MapSet.new(),
        do: Path.expand(file)
  end

  # config/config.exs lists the active umbrella apps. An app without test
  # files runs no suite, so it is not expected.
  defp expected_apps do
    root = Units.root()

    :goodbase
    |> Application.get_env(:active_apps, [:unknown_umbrella])
    |> Enum.filter(
      &(Path.wildcard(Path.join([root, "apps", "#{&1}", "test", "**", "*_test.exs"])) != [])
    )
    |> MapSet.new()
  end

  defp app do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get(), do: Mix.Project.config()[:app]
  end
end
