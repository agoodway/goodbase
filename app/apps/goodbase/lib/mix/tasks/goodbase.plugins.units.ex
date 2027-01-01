defmodule Mix.Tasks.Goodbase.Plugins.Units do
  @shortdoc "Writes or checks the test results a plugin ships for its units"

  @moduledoc """
  Writes the test results a plugin ships with its code, from a run of its
  full test suite in a Goodbase checkout. Copy the plugin into the
  checkout's `apps/`, admit it in config, then run from the umbrella root:

      mix test apps/goodbase_crm/test
      mix goodbase.plugins.units goodbase_crm
      mix goodbase.plugins.units goodbase_crm --check

  The first form writes `priv/goodbase/unit_results.json` in the plugin, for
  the plugin to commit. It holds each outcome of the plugin's units with its
  result, the Goodbase commit the tests ran against and a fingerprint of the
  plugin's code. See `GoodBase.Features.PluginResults` for the format.

  `--check` writes nothing. It fails when an outcome has no passing test, or
  when the committed file is out of date: the plugin's code or an outcome's
  result changed since it was written. A new Goodbase commit alone doesn't
  make it out of date. Run it in the plugin's CI.

  Both refuse unless the last test run in this checkout ran the app's whole
  suite, with no filter such as a file, `--only` or `--failed`, on the
  plugin's code as it is now, and the catalog lists the plugin's units
  without a problem.
  """

  use Mix.Task

  alias GoodBase.Features.{Catalog, PluginResults, Results}
  alias Mix.Tasks.Goodbase.Units

  @requirements ["compile"]
  @file_name "priv/goodbase/unit_results.json"

  @impl Mix.Task
  @doc "Writes or checks the plugin's shipped results, as the module docs say."
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, app} = parse(args)
    root = Units.root()
    catalog = Catalog.build(strict: false)
    id = plugin!(catalog, app)

    case Enum.filter(catalog.problems, &(&1.plugin == id)) do
      [] ->
        :ok

      problems ->
        Mix.raise(
          "The feature catalog has problems with #{id}'s units. Fix them first:\n" <>
            Enum.map_join(problems, "\n", &"  #{&1.source}: #{&1.message}")
        )
    end

    units = Enum.filter(catalog.units, &(&1.plugin == id))
    if units == [], do: Mix.raise("#{id} declares no units. Declare one in its feature source")

    run = run!(app)
    dir = dir!(app, root)
    print = PluginResults.fingerprint(dir)

    unless match?(%{fingerprint: ^print}, Results.plugin(run, id)),
      do:
        Mix.raise(
          "#{app}'s code changed after its tests ran, so their results may not hold for it. Run mix test apps/#{app}/test again"
        )

    file = PluginResults.build(id, units, run, print)
    gaps = Enum.reject(file.results, &(&1.status == :passed))

    if opts[:check], do: check!(dir, file, gaps, app), else: write(dir, file, gaps, app)
  end

  defp parse(args) do
    case OptionParser.parse(args, strict: [check: :boolean]) do
      {opts, [app], []} ->
        {opts, String.to_atom(app)}

      _ ->
        Mix.raise("Usage: mix goodbase.plugins.units <app> [--check], such as goodbase_crm")
    end
  end

  defp plugin!(catalog, app) do
    case Enum.find(catalog.plugins, fn {_id, plugin_app} -> plugin_app == app end) do
      {id, _} ->
        id

      nil ->
        Mix.raise(
          "#{app} is not an installed plugin with a feature source. Admit it in :extra_plugins with :feature_source in allowed_kinds, and register `%{kind: :feature_source, ...}` in its registrations"
        )
    end
  end

  defp dir!(app, root) do
    dir = Path.join([root, "apps", to_string(app)])

    if PluginResults.umbrella?(app, root),
      do: dir,
      else:
        Mix.raise(
          "#{app} is not in #{Path.relative_to_cwd(Path.join(root, "apps"))}. Copy the plugin there and run its tests, as its CI does"
        )
  end

  defp run!(app) do
    target =
      case Units.target() do
        {:ok, target} -> target
        {:error, reason} -> Mix.raise("No test results: #{reason}")
      end

    rerun = "Run mix test apps/#{app}/test with no other filter first"

    case Results.read(target.dir, target.commit) do
      {:ok, run} ->
        if to_string(app) in run.apps,
          do: run,
          else: Mix.raise("The last test run didn't run #{app}'s whole suite. #{rerun}")

      {:error, :missing} ->
        Mix.raise("No test run for Goodbase #{short(target.commit)}. #{rerun}")

      {:error, {:invalid, file}} ->
        Mix.raise("#{file} is not a results file. #{rerun}")
    end
  end

  defp write(dir, file, gaps, app) do
    path = PluginResults.write!(dir, file)

    Mix.shell().info(
      "Wrote #{Path.relative_to_cwd(path)}: #{length(file.results)} outcomes tested against Goodbase #{short(file.goodbase_commit)}. Commit it with the plugin's code."
    )

    print_gaps(gaps, app)
    :ok
  end

  defp check!(dir, file, gaps, app) do
    stale = PluginResults.stale(dir, file)
    print_gaps(gaps, app)

    if stale,
      do:
        Mix.shell().error(
          "#{@file_name} #{stale}. Run mix goodbase.plugins.units #{app} and commit the file."
        )

    if stale || gaps != [], do: exit({:shutdown, 1})

    Mix.shell().info(
      "#{@file_name} matches the plugin's code and every outcome has a passing test."
    )

    :ok
  end

  defp print_gaps([], _app), do: :ok

  defp print_gaps(gaps, app) do
    Mix.shell().error(
      "#{length(gaps)} #{if length(gaps) == 1, do: "outcome has", else: "outcomes have"} no passing test:"
    )

    for gap <- gaps,
        do: Mix.shell().error("  #{gap.unit} #{gap.outcome}: #{hint(gap.status, gap, app)}")
  end

  defp hint(:failed, _gap, app), do: "its test failed. Run mix test apps/#{app}/test and fix it"
  defp hint(:skipped, _gap, _app), do: "its test was skipped or excluded. Run it"

  defp hint(:no_test, gap, _app),
    do:
      "no test. Tag one with @tag unit: #{inspect(gap.unit)}, outcome: #{inspect(gap.outcome)} and call run_unit in it"

  defp short(commit), do: String.slice(commit, 0, 7)
end
