defmodule GoodBase.Features.PluginResults do
  @moduledoc """
  The test results a plugin ships with its code, in
  `priv/goodbase/unit_results.json`:

      {"format": 1, "plugin": "goodbase.crm",
       "fingerprint": "sha256:<64 hex>",
       "goodbase_commit": "<40 or 64 hex>",
       "results": [{"unit": "goodbase.crm.contacts.create", "outcome": "success",
                    "status": "passed", "queries": 31, "budget": 40}]}

  `mix goodbase.plugins.units` writes it in a Goodbase checkout after the
  plugin's full test suite, and the plugin commits it. It lists every outcome
  the plugin's units declare, with `status` `passed`, `failed`, `skipped`
  or `no_test`. `goodbase_commit` is the Goodbase commit the tests ran
  against.

  The fingerprint covers the code a product runs: every file under `lib/`,
  `src/` and `priv/`, by path and contents, except this file and names
  starting with a dot. A git dependency, a Hex package and a copy in a
  Goodbase checkout's `apps/` hold the same files there, so they get the
  same fingerprint. Tests and docs are left out because a Hex package
  leaves them out, and `mix.exs` because a Hex release often rewrites its
  git dependencies as version requirements, while the product's lock picks
  the versions that run. A product's `mix test` uses the shipped results
  only while the fingerprint matches the installed code.
  """

  alias GoodBase.Features.{Catalog, Results}

  @format 1
  @path ["priv", "goodbase", "unit_results.json"]
  @statuses ~w(passed failed skipped no_test)
  @commit ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/
  @outcomes Map.new(Catalog.outcomes(), &{Atom.to_string(&1), &1})

  @type status :: :passed | :failed | :skipped | :no_test
  @type result :: %{
          unit: String.t(),
          outcome: GoodBase.Features.Source.outcome(),
          status: status(),
          queries: non_neg_integer() | nil,
          budget: non_neg_integer() | nil
        }
  @type t :: %{
          plugin: String.t(),
          fingerprint: String.t(),
          goodbase_commit: String.t(),
          results: [result()]
        }

  @doc "Where a plugin rooted at `dir` keeps its shipped results."
  @spec path(Path.t()) :: Path.t()
  def path(dir), do: Path.join([dir | @path])

  @doc "The fingerprint of the plugin code rooted at `dir`. See the module docs."
  @spec fingerprint(Path.t()) :: String.t()
  def fingerprint(dir) do
    shipped = Path.join(@path)

    files =
      ~w(lib src priv)
      |> Enum.flat_map(&Path.wildcard(Path.join([dir, &1, "**"])))
      |> Enum.map(&Path.relative_to(Path.expand(&1, dir), dir))
      |> Enum.reject(&(&1 == shipped))
      |> Enum.filter(&File.regular?(Path.join(dir, &1)))
      |> Enum.sort()

    hash =
      Enum.reduce(files, :crypto.hash_init(:sha256), fn file, acc ->
        body = File.read!(Path.join(dir, file))

        :crypto.hash_update(acc, [file, 0, Integer.to_string(byte_size(body)), 0, body])
      end)

    "sha256:" <> Base.encode16(:crypto.hash_final(hash), case: :lower)
  end

  @doc """
  The shipped results for `plugin`'s units from a run of its tests. Each
  declared outcome gets the run's result, or `no_test`.
  """
  @spec build(String.t(), [Catalog.unit()], Results.run(), String.t()) :: t()
  def build(plugin, units, run, fingerprint) do
    results =
      for unit <- units, outcome <- Catalog.outcomes(), Map.has_key?(unit.outcomes, outcome) do
        result =
          Enum.find(
            run.results,
            &(&1.unit == unit.id and &1.outcome == outcome and &1[:plugin] == nil)
          )

        case result do
          nil ->
            %{unit: unit.id, outcome: outcome, status: :no_test, queries: nil, budget: nil}

          %{status: :not_run} ->
            %{unit: unit.id, outcome: outcome, status: :skipped, queries: nil, budget: nil}

          r ->
            Map.take(r, [:unit, :outcome, :status, :queries, :budget])
        end
      end

    %{plugin: plugin, fingerprint: fingerprint, goodbase_commit: run.commit, results: results}
  end

  @doc "The file's contents, as `write!/2` stores them."
  @spec encode(t()) :: iodata()
  def encode(file) do
    body = %{
      "format" => @format,
      "plugin" => file.plugin,
      "fingerprint" => file.fingerprint,
      "goodbase_commit" => file.goodbase_commit,
      "results" =>
        file.results
        |> Enum.sort_by(
          &{&1.unit, Enum.find_index(Catalog.outcomes(), fn o -> o == &1.outcome end)}
        )
        |> Enum.map(
          &%{
            "unit" => &1.unit,
            "outcome" => Atom.to_string(&1.outcome),
            "status" => Atom.to_string(&1.status),
            "queries" => &1.queries,
            "budget" => &1.budget
          }
        )
    }

    [Jason.encode_to_iodata!(body, pretty: true), "\n"]
  end

  @doc "Writes the file into the plugin rooted at `dir`."
  @spec write!(Path.t(), t()) :: Path.t()
  def write!(dir, file) do
    path = path(dir)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, encode(file))
    path
  end

  @doc "Reads the file shipped with the plugin rooted at `dir`."
  @spec read(Path.t()) :: {:ok, t()} | {:error, :missing | :invalid}
  def read(dir) do
    case File.read(path(dir)) do
      {:ok, body} -> decode(body)
      {:error, _} -> {:error, :missing}
    end
  end

  @doc """
  What is wrong with the file committed in the plugin rooted at `dir`,
  given the `fresh` one, such as "is missing", or `nil`. It is out of date when it names another
  plugin, its fingerprint differs, or an outcome or its status differs. The
  Goodbase commit and query counts may differ, so a new Goodbase commit
  alone never makes it out of date.
  """
  @spec stale(Path.t(), t()) :: String.t() | nil
  def stale(dir, fresh) do
    case read(dir) do
      {:ok, %{plugin: plugin}} when plugin != fresh.plugin ->
        "names #{plugin}, not #{fresh.plugin}"

      {:ok, %{fingerprint: fingerprint}} when fingerprint != fresh.fingerprint ->
        "is out of date: the plugin's code changed since it was written"

      {:ok, committed} ->
        if outcomes(committed) == outcomes(fresh),
          do: nil,
          else: "is out of date: an outcome or its result changed since it was written"

      {:error, :missing} ->
        "is missing"

      {:error, :invalid} ->
        "is not a results file"
    end
  end

  defp outcomes(file),
    do: file.results |> Enum.map(&{&1.unit, &1.outcome, &1.status}) |> Enum.sort()

  @doc """
  What a checkout's tests use for each installed plugin with units: its
  shipped results when its fingerprint matches the installed code, or the
  reason they're left out. A plugin that is an app of the umbrella at
  `root` is `:in_umbrella`, because the checkout's own tests are its tests.
  Each plugin also gets the fingerprint of its code as installed, so a
  later step can tell whether the code changed after these tests ran.
  Returns the plugins, as `Results` stores them, and the results to merge,
  each marked with its plugin and Goodbase commit.
  """
  @spec shipped(Catalog.t(), Path.t()) :: {[Results.plugin()], [Results.result()]}
  def shipped(%Catalog{plugins: plugins}, root) do
    plugins
    |> Enum.sort()
    |> Enum.map(fn {id, app} -> shipped(id, app, root) end)
    |> Enum.unzip()
    |> then(fn {states, results} -> {states, List.flatten(results)} end)
  end

  defp shipped(id, app, root) do
    case installed(app, root) do
      :in_umbrella ->
        dir = Path.join([root, "apps", to_string(app)])
        {plugin(id, :in_umbrella, nil, fingerprint(dir)), []}

      {:ok, dir} ->
        shipped(id, dir, read(dir), fingerprint(dir))

      :error ->
        {plugin(id, :invalid, nil, nil), []}
    end
  end

  defp shipped(id, _dir, {:ok, %{plugin: id, fingerprint: print} = file}, print) do
    results =
      for r <- file.results, r.status != :no_test do
        status = if r.status == :skipped, do: :not_run, else: r.status
        Map.merge(r, %{status: status, plugin: id, goodbase_commit: file.goodbase_commit})
      end

    {plugin(id, :matched, file.goodbase_commit, print), results}
  end

  defp shipped(id, _dir, {:ok, %{plugin: id} = file}, print),
    do: {plugin(id, :out_of_date, file.goodbase_commit, print), []}

  defp shipped(id, _dir, {:error, :missing}, print), do: {plugin(id, :none, nil, print), []}
  defp shipped(id, _dir, _invalid, print), do: {plugin(id, :invalid, nil, print), []}

  defp plugin(id, state, commit, print),
    do: %{id: id, state: state, goodbase_commit: commit, fingerprint: print}

  @doc """
  Where the plugin app's code is installed: `:in_umbrella` when it is an app
  of the umbrella at `root`, else the root of its source, a dependency's
  folder, found from where its modules were compiled.
  """
  @spec installed(atom(), Path.t()) :: :in_umbrella | {:ok, Path.t()} | :error
  def installed(app, root) do
    if umbrella?(app, root), do: :in_umbrella, else: compiled_from(app)
  end

  @doc "Whether `app` is an app of the umbrella at `root`."
  @spec umbrella?(atom(), Path.t()) :: boolean()
  def umbrella?(app, root),
    do: File.regular?(Path.join([root, "apps", to_string(app), "mix.exs"]))

  defp compiled_from(app) do
    modules =
      case :application.get_key(app, :modules) do
        {:ok, modules} -> modules
        :undefined -> []
      end

    Enum.find_value(modules, :error, fn module ->
      with true <- Code.ensure_loaded?(module),
           source when is_list(source) <- module.module_info(:compile)[:source],
           dir when is_binary(dir) <- project_dir(Path.dirname(List.to_string(source))) do
        {:ok, dir}
      else
        _ -> nil
      end
    end)
  end

  defp project_dir(dir) do
    cond do
      File.regular?(Path.join(dir, "mix.exs")) -> dir
      Path.dirname(dir) == dir -> nil
      true -> project_dir(Path.dirname(dir))
    end
  end

  defp decode(body) do
    with {:ok,
          %{
            "format" => @format,
            "plugin" => plugin,
            "fingerprint" => "sha256:" <> _ = fingerprint,
            "goodbase_commit" => commit,
            "results" => results
          }}
         when is_binary(plugin) and is_binary(commit) and is_list(results) <- Jason.decode(body),
         true <- Regex.match?(@commit, commit),
         {:ok, results} <- results(results) do
      {:ok,
       %{plugin: plugin, fingerprint: fingerprint, goodbase_commit: commit, results: results}}
    else
      _ -> {:error, :invalid}
    end
  end

  defp results(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn
      %{"unit" => unit, "outcome" => outcome, "status" => status} = e, {:ok, acc}
      when is_binary(unit) and is_map_key(@outcomes, outcome) and status in @statuses ->
        if count?(e["queries"]) and count?(e["budget"]) do
          r = %{
            unit: unit,
            outcome: @outcomes[outcome],
            status: String.to_existing_atom(status),
            queries: e["queries"],
            budget: e["budget"]
          }

          {:cont, {:ok, [r | acc]}}
        else
          {:halt, :error}
        end

      _, _ ->
        {:halt, :error}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      :error -> :error
    end
  end

  defp count?(n), do: is_nil(n) or (is_integer(n) and n >= 0)
end
