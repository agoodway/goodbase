defmodule Mix.Tasks.Goodbase.Units do
  @shortdoc "Lists each unit, its outcomes and the outcomes with no passing test"

  @moduledoc """
  Lists every unit in the feature catalog, its outcomes and the result of
  the tests tagged with each one, then the outcomes with no passing test.
  Run the tests first, from the umbrella root:

      mix test
      mix goodbase.units
      mix goodbase.units --json

  It exits with status 1 when an outcome has no passing test, or the catalog
  or a browser recipe has a problem.

  ## Plugins' units

  Each unit names its owner: the host, or the plugin that declares it. A
  plugin ships its own test results (see `mix goodbase.plugins.units`), and
  `mix test` uses them while they match the installed code. An outcome
  passed that way says which plugin's tests passed and against which
  Goodbase commit. This product's own test tagged with a plugin's unit
  replaces the plugin's result, even when it fails.

  An outcome of an installed plugin with no passing test is listed under
  the plugin and doesn't change the exit status, because only the plugin
  can fix it. It does when the plugin is an app of this umbrella, as in the
  plugin's own CI, or when this product's own test for it failed.

  It also lists the browser recipes of `verify-goodbase` that label a step
  with each outcome, such as `(members.add: success)`, and the outcomes no
  recipe has a step for. A missing step never fails, because some outcomes
  are not worth a browser run. See `GoodBase.Features.Recipes`.

  An outcome is `passed` or `failed`, `skipped` when its tagged test was
  skipped or excluded, `no_test` when a full run had no test tagged with it,
  and `not_run` when the run was partial or no run exists for the commit.

  ## Where results are

  `GoodBase.Features.ResultsFormatter` writes the results of each `mix test`
  run, and this task reads them for the same commit:

    * the directory is `GOODBASE_TEST_RESULTS`, or `_build/test/unit_results`
      under the umbrella root. A plugin copied into the umbrella's `apps/`
      writes there too.
    * the commit is `GOODBASE_TEST_COMMIT`, a full lowercase hash, or
      `git rev-parse HEAD`. When the commit comes from git and the worktree
      has changes, results go to `uncommitted/` in that directory instead,
      because they are not the commit's. Each run there replaces the last.

  ## JSON

      {"commit": "<hash>",
       "results": {"state": "full | partial | missing | invalid | unavailable",
                   "run_at": "<ISO 8601> | null", "uncommitted": false,
                   "dir": "<path>", "reason": "<text> | null", "apps": ["goodbase"]},
       "units": [{"id": "members.add", "name": "Add a member", "feature": "members",
                  "plugin": null,
                  "source": "...", "operations": [{"name": "members.invite", "revision": 1}],
                  "routes": ["/dashboard/accounts/:account_slug/users/new"],
                  "outcomes": [{"outcome": "success", "must": "...", "status": "passed",
                                "queries": 60, "budget": 66, "recipes": ["account-users"],
                                "plugin": null, "goodbase_commit": null}]}],
       "gaps": [{"unit": "members.add", "outcome": "rejected", "status": "no_test"}],
       "plugin_gaps": [{"plugin": "goodbase.crm", "unit": "goodbase.crm.contacts.create",
                        "outcome": "rejected", "status": "no_test"}],
       "plugins": [{"id": "goodbase.crm", "app": "goodbase_crm", "in_umbrella": false,
                    "results": "matched | out_of_date | none | invalid | in_umbrella | null",
                    "goodbase_commit": "<hash> | null"}],
       "over_limit": [{"name": "goodbase.crm.contacts.merge", "revision": 1}],
       "recipes": [{"id": "account-users", "path": ".claude/skills/verify-goodbase/features/account-users.md",
                    "app": null}],
       "no_browser_step": [{"unit": "members.remove", "outcome": "invalid"}],
       "problems": [{"source": "...", "message": "..."}]}
  """

  use Mix.Task

  alias GoodBase.Features.{Catalog, PluginResults, Recipes, Results}

  # "compile" alone skips config/user_app.runtime.exs, where products list their units.
  @requirements ["app.config"]
  @commit ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/

  @typedoc "Where results go: the directory, the commit and whether it has uncommitted changes."
  @type target :: %{dir: Path.t(), commit: String.t(), uncommitted?: boolean()}

  @impl Mix.Task
  @doc "Prints the units report described in the module docs."
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, _, invalid} = OptionParser.parse(args, strict: [json: :boolean])
    if invalid != [], do: Mix.raise("unknown option(s). Use mix goodbase.units [--json]")

    umbrella = root()
    repo = Path.dirname(umbrella)
    report = report(Catalog.build(strict: false), target(), Recipes.load(repo), {repo, umbrella})

    if opts[:json],
      do: Mix.shell().info(Jason.encode_to_iodata!(json(report), pretty: true)),
      else: print(report)

    if report.gaps != [] or report.problems != [], do: exit({:shutdown, 1})
    :ok
  end

  @doc """
  The umbrella root, such as `app/`, also from one of its apps, including a
  plugin copied into `apps/` whose `mix.exs` keeps its own `deps_path`.
  """
  @spec root() :: Path.t()
  def root do
    project = Path.dirname(Mix.Project.project_file() || Path.expand("mix.exs"))
    umbrella = Path.expand("../..", project)

    cond do
      parent = Mix.Project.parent_umbrella_project_file() -> Path.dirname(parent)
      Path.basename(Path.dirname(project)) == "apps" and umbrella?(umbrella) -> umbrella
      true -> Path.dirname(Mix.Project.deps_path())
    end
  end

  defp umbrella?(dir) do
    case File.read(Path.join(dir, "mix.exs")) do
      {:ok, source} -> source =~ "apps_path"
      _ -> false
    end
  end

  @doc """
  Where this checkout's test results go: the directory, the commit and
  whether the commit has uncommitted changes. See the module docs.
  """
  @spec target() :: {:ok, target()} | {:error, String.t()}
  def target do
    root = root()

    dir =
      case System.get_env("GOODBASE_TEST_RESULTS") do
        blank when blank in [nil, ""] -> Path.join([root, "_build", "test", "unit_results"])
        dir -> Path.expand(dir, root)
      end

    case System.get_env("GOODBASE_TEST_COMMIT") do
      blank when blank in [nil, ""] ->
        from_git(root, dir)

      commit ->
        if Regex.match?(@commit, commit),
          do: {:ok, %{dir: dir, commit: commit, uncommitted?: false}},
          else:
            {:error,
             "GOODBASE_TEST_COMMIT is #{inspect(commit)}. Set it to a full lowercase hash, such as the output of git rev-parse HEAD"}
    end
  end

  defp from_git(root, dir) do
    with {:ok, commit} <- git(root, ["rev-parse", "HEAD"]),
         true <- Regex.match?(@commit, commit) || {:error, "git rev-parse HEAD printed #{commit}"},
         {:ok, changes} <- git(root, ["status", "--porcelain", "--", ":/" | outside(root, dir)]) do
      uncommitted? = changes != ""

      {:ok,
       %{
         dir: if(uncommitted?, do: Path.join(dir, "uncommitted"), else: dir),
         commit: commit,
         uncommitted?: uncommitted?
       }}
    end
  end

  # Results written inside the worktree must not make it look changed.
  defp outside(root, dir) do
    case Path.relative_to(dir, root) do
      ^dir -> []
      relative -> [":(exclude)#{relative}"]
    end
  end

  defp git(root, args) do
    case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
      {out, 0} ->
        {:ok, String.trim(out)}

      {out, _} ->
        {:error,
         "git #{hd(args)} failed: #{String.trim(out)}. Set GOODBASE_TEST_COMMIT to the commit under test"}
    end
  rescue
    ErlangError ->
      {:error, "git is not installed. Set GOODBASE_TEST_COMMIT to the commit under test"}
  end

  defp report(catalog, target, recipes, {root, umbrella}) do
    {results, run} = results(target)
    steps = Recipes.steps(recipes)

    plugins = Map.new(catalog.plugins, fn {id, app} -> {id, plugin(run, id, app, umbrella)} end)

    units =
      for unit <- catalog.units do
        outcomes =
          for outcome <- Catalog.outcomes(), Map.has_key?(unit.outcomes, outcome) do
            Map.merge(
              %{
                outcome: outcome,
                must: unit.outcomes[outcome],
                recipes: Map.get(steps, {unit.id, Atom.to_string(outcome)}, [])
              },
              Results.outcome(run, unit.id, outcome)
            )
          end

        Map.put(unit, :outcomes, outcomes)
      end

    # A dependency plugin's gap is the plugin's to fix, unless this
    # product's own test for it ran.
    {plugin_gaps, gaps} =
      for unit <- units, o <- unit.outcomes, o.status != :passed do
        %{unit: unit.id, outcome: o.outcome, status: o.status, plugin: unit.plugin}
      end
      |> Enum.split_with(fn gap ->
        own? = gap.status in [:failed, :skipped] and own?(units, gap)
        gap.plugin != nil and not plugins[gap.plugin].in_umbrella and not own?
      end)

    %{
      results: results,
      units: units,
      gaps: Enum.map(gaps, &Map.delete(&1, :plugin)),
      plugin_gaps: plugin_gaps,
      plugins: plugins,
      over_limit: catalog.over_limit,
      recipes: recipes,
      no_browser_step:
        for(u <- units, o <- u.outcomes, o.recipes == [], do: %{unit: u.id, outcome: o.outcome}),
      problems: catalog.problems ++ Recipes.problems(catalog, recipes, root)
    }
  end

  defp plugin(run, id, app, umbrella) do
    shipped = Results.plugin(run, id)

    # The run says whether the plugin was an app of the umbrella it tested.
    in_umbrella =
      if shipped,
        do: shipped.state == :in_umbrella,
        else: PluginResults.umbrella?(app, umbrella)

    %{
      id: id,
      app: app,
      in_umbrella: in_umbrella,
      results: shipped && shipped.state,
      goodbase_commit: shipped && shipped.goodbase_commit
    }
  end

  defp own?(units, gap) do
    unit = Enum.find(units, &(&1.id == gap.unit))
    Enum.any?(unit.outcomes, &(&1.outcome == gap.outcome and &1.plugin == nil))
  end

  defp results({:error, reason}),
    do:
      {%{
         state: :unavailable,
         reason: reason,
         commit: nil,
         uncommitted?: false,
         dir: nil,
         apps: []
       }, nil}

  defp results({:ok, target}) do
    base = %{commit: target.commit, uncommitted?: target.uncommitted?, dir: target.dir, apps: []}

    case Results.read(target.dir, target.commit) do
      {:ok, run} ->
        state = if run.partial, do: :partial, else: :full
        {Map.merge(base, %{state: state, run_at: run.run_at, reason: nil, apps: run.apps}), run}

      {:error, :missing} ->
        {Map.merge(base, %{state: :missing, reason: "no test run for this commit"}), nil}

      {:error, {:invalid, file}} ->
        {Map.merge(base, %{state: :invalid, reason: "#{file} is not a results file"}), nil}
    end
  end

  defp print(%{units: []} = report) do
    Mix.shell().info("No units are declared. See GoodBase.Features.Source to declare one.")
    print_problems(report.problems)
  end

  defp print(report) do
    width =
      report.units
      |> Enum.flat_map(& &1.outcomes)
      |> Enum.map(&(&1.outcome |> Atom.to_string() |> String.length()))
      |> Enum.max(fn -> 0 end)

    for unit <- report.units do
      owner = if unit.plugin, do: " (plugin #{unit.plugin})", else: ""
      Mix.shell().info("#{unit.id}: #{unit.name}#{owner}")

      for o <- unit.outcomes do
        name = o.outcome |> Atom.to_string() |> String.pad_trailing(width)

        Mix.shell().info(
          String.trim_trailing(
            "  #{name}  #{String.pad_trailing(label(o.status), 8)}#{by(o)}#{queries(o)}#{browser(o)}"
          )
        )
      end
    end

    Mix.shell().info("\n" <> header(report.results))

    case report.gaps do
      [] ->
        Mix.shell().info("Every outcome has a passing test.")

      gaps ->
        Mix.shell().info("#{length(gaps)} #{noun(gaps)} no passing test:")

        for gap <- gaps,
            do: Mix.shell().info("  #{gap.unit} #{gap.outcome}: #{hint(gap, report.results)}")
    end

    print_plugin_gaps(report)
    print_over_limit(report.over_limit)
    print_browser(report.no_browser_step)
    print_problems(report.problems)
  end

  defp print_plugin_gaps(report) do
    for {id, gaps} <- Enum.group_by(report.plugin_gaps, & &1.plugin) |> Enum.sort() do
      plugin = report.plugins[id]

      Mix.shell().info(
        "\nPlugin #{id}: #{length(gaps)} #{noun(gaps)} no passing test. Only the plugin can fix #{if length(gaps) == 1, do: "it", else: "them"}, so this check still passes. #{plugin_hint(plugin, report.results)}"
      )

      for gap <- gaps, do: Mix.shell().info("  #{gap.unit} #{gap.outcome}: #{label(gap.status)}")
    end
  end

  defp plugin_hint(%{results: :none} = p, _),
    do:
      "#{p.id} ships no test results. To prove an outcome here, tag one of this product's tests with its unit"

  defp plugin_hint(%{results: :out_of_date} = p, _),
    do:
      "#{p.id}'s shipped results don't match its installed code, so they aren't used. Install a version whose results match, or tag one of this product's tests with its unit"

  defp plugin_hint(%{results: :invalid} = p, _),
    do:
      "#{p.id}'s priv/goodbase/unit_results.json or its installed code can't be read, so its results aren't used"

  defp plugin_hint(%{results: :matched} = p, _),
    do: "#{p.id}'s own tests, run on Goodbase #{short(p.goodbase_commit)}, don't pass these"

  defp plugin_hint(_plugin, results),
    do: "No test run includes its results. #{run_hint(results)}"

  defp run_hint(%{state: :partial}), do: "Run every test with mix test from the umbrella root."
  defp run_hint(_), do: "Run mix test from the umbrella root."

  defp print_over_limit([]), do: :ok

  defp print_over_limit(keys) do
    Mix.shell().info(
      "\nNot observed, over the limit of #{Catalog.limit()} operations: #{Enum.map_join(keys, ", ", &operation/1)}. Turn others off with `observe: %{\"name\" => false}` to observe these."
    )
  end

  defp operation({name, 1}), do: name
  defp operation({name, revision}), do: "#{name} revision #{revision}"

  defp by(%{plugin: nil}), do: ""

  defp by(%{plugin: plugin, goodbase_commit: commit}),
    do: "by #{plugin} on Goodbase #{short(commit)}  "

  defp short(commit), do: String.slice(commit || "", 0, 7)

  defp print_browser([]), do: Mix.shell().info("Every outcome has a browser step.")

  defp print_browser(missing) do
    Mix.shell().info(
      "\n#{length(missing)} #{if length(missing) == 1, do: "outcome has", else: "outcomes have"} no browser step. Where a browser run should prove one, label a recipe step such as (orders.checkout: success):"
    )

    for m <- missing, do: Mix.shell().info("  #{m.unit} #{m.outcome}")
  end

  defp browser(%{recipes: []}), do: ""
  defp browser(%{recipes: ids}), do: "  browser: #{Enum.join(ids, ", ")}"

  defp print_problems([]), do: :ok

  defp print_problems(problems) do
    Mix.shell().error("\nThe feature catalog or a browser recipe has these problems:")
    for p <- problems, do: Mix.shell().error("  #{p.source}: #{p.message}")
  end

  defp label(:no_test), do: "no test"
  defp label(:not_run), do: "not run"
  defp label(status), do: Atom.to_string(status)

  defp queries(%{queries: nil}), do: ""
  defp queries(%{queries: 1, budget: nil}), do: "1 query"
  defp queries(%{queries: q, budget: nil}), do: "#{q} queries"
  defp queries(%{queries: q, budget: b}), do: "#{q} of #{b} queries"

  defp noun([_]), do: "outcome has"
  defp noun(_), do: "outcomes have"

  defp header(%{state: :unavailable, reason: reason}), do: "No test results: #{reason}."

  defp header(results) do
    where =
      "#{String.slice(results.commit, 0, 7)}#{if results.uncommitted?, do: " with uncommitted changes"} in #{Path.relative_to_cwd(results.dir)}"

    case results.state do
      :full -> "Results: full run at #{DateTime.to_iso8601(results.run_at)} for #{where}."
      :partial -> "Results: partial run at #{DateTime.to_iso8601(results.run_at)} for #{where}."
      :missing -> "No test results for #{where}. Run mix test from the umbrella root first."
      :invalid -> "No test results for #{where}: #{results.reason}. Run mix test again."
    end
  end

  defp hint(%{status: :failed}, _), do: "its test failed. Run mix test and fix it"

  defp hint(%{status: :skipped}, _),
    do: "its test was skipped or excluded. Run it, or remove the skip"

  defp hint(%{status: :no_test} = gap, _),
    do:
      "no test. Tag one with @tag unit: #{inspect(gap.unit)}, outcome: #{inspect(gap.outcome)} and call run_unit in it"

  defp hint(%{status: :not_run}, %{state: :partial}),
    do: "the last run was partial. Run every test with mix test from the umbrella root"

  defp hint(%{status: :not_run}, _), do: "no test run. Run mix test from the umbrella root"

  defp json(report) do
    r = report.results

    %{
      commit: r.commit,
      results: %{
        state: r.state,
        run_at: if(r[:run_at], do: DateTime.to_iso8601(r.run_at)),
        uncommitted: r.uncommitted?,
        dir: r.dir,
        reason: r.reason,
        apps: r.apps
      },
      units:
        Enum.map(report.units, fn unit ->
          %{
            id: unit.id,
            name: unit.name,
            feature: unit.feature,
            plugin: unit.plugin,
            source: unit.source,
            operations: Enum.map(unit.operations, fn {n, rev} -> %{name: n, revision: rev} end),
            routes: unit.routes,
            outcomes:
              Enum.map(
                unit.outcomes,
                &%{
                  outcome: &1.outcome,
                  must: &1.must,
                  status: &1.status,
                  queries: &1.queries,
                  budget: &1.budget,
                  recipes: &1.recipes,
                  plugin: &1.plugin,
                  goodbase_commit: &1.goodbase_commit
                }
              )
          }
        end),
      gaps: report.gaps,
      plugin_gaps: report.plugin_gaps,
      plugins: report.plugins |> Map.values() |> Enum.sort_by(& &1.id),
      over_limit: Enum.map(report.over_limit, fn {n, rev} -> %{name: n, revision: rev} end),
      recipes: Enum.map(report.recipes, &Map.take(&1, [:id, :path, :app])),
      no_browser_step: report.no_browser_step,
      problems: Enum.map(report.problems, &Map.take(&1, [:source, :message]))
    }
  end
end
