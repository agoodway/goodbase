defmodule GoodBase.Features.Results do
  @moduledoc """
  Test results per unit and outcome for one commit, stored as JSON in a
  directory:

      {"format": 1, "commit": "<40 or 64 hex>", "run_at": "2026-12-26T12:00:00Z",
       "partial": false, "apps": ["goodbase", "goodbase_web"],
       "plugins": [{"id": "goodbase.crm", "state": "matched",
                    "goodbase_commit": "<40 or 64 hex>",
                    "fingerprint": "sha256:<64 hex>"}],
       "results": [{"unit": "members.add", "outcome": "success",
                    "status": "passed", "queries": 9, "budget": 15},
                   {"unit": "goodbase.crm.contacts.create", "outcome": "success",
                    "status": "passed", "queries": 31, "budget": 40,
                    "plugin": "goodbase.crm", "goodbase_commit": "<40 or 64 hex>"}]}

  `apps` lists the umbrella apps whose whole suite ran. A result with
  `plugin` is that plugin's own, shipped with its code (see
  `GoodBase.Features.PluginResults`) and tested against `goodbase_commit`,
  which may differ from `commit`. A result without one comes from this
  checkout's tests. `plugins` says, for each installed plugin with units,
  whether its shipped results were used: `matched` (its code matches
  them), `out_of_date` (its code changed after its tests ran), `none` (it
  ships none), `invalid` (its file or its installed code can't be read)
  or `in_umbrella` (the plugin is an app here, so this checkout's tests
  are its tests). `fingerprint` is its installed code's when the tests ran.

  A full run is `<commit>.json` and a partial one `<commit>.partial.json`, so
  a partial run never replaces a full one. `read/2` prefers the full run and
  returns nothing for any other commit. An outcome without a result is never
  a pass; `outcome/3` says why it has none.
  """

  @format 1
  @statuses %{"passed" => :passed, "failed" => :failed, "not_run" => :not_run}
  @plugin_states Map.new(
                   [:matched, :out_of_date, :none, :invalid, :in_umbrella],
                   &{Atom.to_string(&1), &1}
                 )
  @outcomes Map.new(
              GoodBase.Features.Catalog.outcomes(),
              &{Atom.to_string(&1), &1}
            )
  @commit ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/

  @type status :: :passed | :failed | :not_run
  @type result :: %{
          required(:unit) => String.t(),
          required(:outcome) => GoodBase.Features.Source.outcome(),
          required(:status) => status(),
          required(:queries) => non_neg_integer() | nil,
          required(:budget) => non_neg_integer() | nil,
          optional(:plugin) => String.t() | nil,
          optional(:goodbase_commit) => String.t() | nil
        }
  @type plugin_state :: :matched | :out_of_date | :none | :invalid | :in_umbrella
  @type plugin :: %{
          required(:id) => String.t(),
          required(:state) => plugin_state(),
          required(:goodbase_commit) => String.t() | nil,
          optional(:fingerprint) => String.t() | nil
        }
  @type run :: %{
          required(:commit) => String.t(),
          required(:run_at) => DateTime.t(),
          required(:partial) => boolean(),
          required(:results) => [result()],
          optional(:apps) => [String.t()],
          optional(:plugins) => [plugin()]
        }

  @doc """
  Writes a run, replacing an earlier run of the same kind for its commit.
  Several results for one unit and outcome combine: any failure fails, then
  any pass passes, and the highest query count is kept. A plugin's shipped
  result is dropped where this checkout's tests have one, even a failure.
  """
  @spec write!(Path.t(), run()) :: Path.t()
  def write!(
        dir,
        %{commit: commit, run_at: %DateTime{} = run_at, partial: partial, results: results} =
          run
      )
      when is_boolean(partial) and is_list(results) do
    commit!(commit)
    {shipped, own} = results |> Enum.map(&entry!/1) |> Enum.split_with(& &1["plugin"])
    tested = MapSet.new(own, &{&1["unit"], &1["outcome"]})

    body = %{
      "format" => @format,
      "commit" => commit,
      "run_at" => DateTime.to_iso8601(DateTime.truncate(run_at, :second)),
      "partial" => partial,
      "apps" => run |> Map.get(:apps, []) |> Enum.map(&to_string/1) |> Enum.sort(),
      "plugins" => run |> Map.get(:plugins, []) |> Enum.map(&plugin!/1),
      "results" =>
        combine(own ++ Enum.reject(shipped, &MapSet.member?(tested, {&1["unit"], &1["outcome"]})))
    }

    path = Path.join(dir, file(commit, partial))
    File.mkdir_p!(dir)
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode_to_iodata!(body, pretty: true))
    File.rename!(tmp, path)
    path
  end

  @doc "Reads the commit's full run, else its partial run."
  @spec read(Path.t(), String.t()) :: {:ok, run()} | {:error, :missing | {:invalid, String.t()}}
  def read(dir, commit) do
    if Regex.match?(@commit, commit || "") do
      Enum.find_value([false, true], {:error, :missing}, &read_file(dir, commit, &1))
    else
      {:error, :missing}
    end
  end

  @doc """
  The results of the commit this release runs. The deploy sets the commit as
  `GOODBASE_DEPLOY_REVISION` and puts its results in `unit_results/` under
  the release root, `RELEASE_ROOT`. Takes the environment, by default the
  process's. Never raises: a missing commit, folder or file is normal.
  """
  @spec deployed(%{optional(String.t()) => String.t()}) ::
          {:ok, run()} | {:error, :no_revision | {:missing | :invalid, String.t()}}
  def deployed(env \\ System.get_env()) do
    root = env["RELEASE_ROOT"]

    case String.trim(env["GOODBASE_DEPLOY_REVISION"] || "") do
      "" ->
        {:error, :no_revision}

      commit when root in [nil, ""] ->
        {:error, {:missing, commit}}

      commit ->
        case read(Path.join(root, "unit_results"), commit) do
          {:ok, run} -> {:ok, run}
          {:error, :missing} -> {:error, {:missing, commit}}
          {:error, {:invalid, _file}} -> {:error, {:invalid, commit}}
        end
    end
  end

  @doc """
  What a run shows for one unit outcome. Besides `:passed` and `:failed`, the
  status is `:skipped` when its test was skipped or excluded, `:no_test` when
  a full run had no test for it, and `:not_run` when the run was partial or
  there is no run. `plugin` names the plugin whose shipped tests gave the
  result, and `goodbase_commit` the Goodbase commit they ran against; both
  are `nil` for this checkout's own tests.
  """
  @spec outcome(run() | nil, String.t(), atom()) :: %{
          status: :passed | :failed | :skipped | :no_test | :not_run,
          queries: non_neg_integer() | nil,
          budget: non_neg_integer() | nil,
          plugin: String.t() | nil,
          goodbase_commit: String.t() | nil
        }
  def outcome(nil, _unit, _outcome), do: none(:not_run)

  def outcome(%{results: results, partial: partial}, unit, outcome) do
    case Enum.find(results, &(&1.unit == unit and &1.outcome == outcome)) do
      nil ->
        none(if partial, do: :not_run, else: :no_test)

      result ->
        base = Map.merge(none(nil), Map.take(result, [:plugin, :goodbase_commit]))

        if result.status == :not_run,
          do: %{base | status: :skipped},
          else: Map.merge(base, Map.take(result, [:status, :queries, :budget]))
    end
  end

  defp none(status),
    do: %{status: status, queries: nil, budget: nil, plugin: nil, goodbase_commit: nil}

  @doc "What the run says about a plugin's shipped results, or nil when it doesn't name the plugin."
  @spec plugin(run() | nil, String.t()) :: plugin() | nil
  def plugin(nil, _id), do: nil
  def plugin(run, id), do: Enum.find(Map.get(run, :plugins, []), &(&1.id == id))

  defp read_file(dir, commit, partial) do
    case File.read(Path.join(dir, file(commit, partial))) do
      {:ok, body} -> decode(body, commit, partial)
      {:error, _} -> nil
    end
  end

  defp file(commit, false), do: commit <> ".json"
  defp file(commit, true), do: commit <> ".partial.json"

  defp commit!(commit) do
    unless is_binary(commit) and Regex.match?(@commit, commit),
      do:
        raise(
          ArgumentError,
          "results commit #{inspect(commit)} must be a full lowercase hash. Use `git rev-parse HEAD`"
        )
  end

  defp entry!(%{unit: unit, outcome: outcome, status: status} = r)
       when is_binary(unit) and status in [:passed, :failed, :not_run] do
    unless outcome in Map.values(@outcomes),
      do: raise(ArgumentError, "result outcome #{inspect(outcome)} for #{unit} is not declarable")

    entry = %{
      "unit" => unit,
      "outcome" => Atom.to_string(outcome),
      "status" => Atom.to_string(status),
      "queries" => count!(Map.get(r, :queries)),
      "budget" => count!(Map.get(r, :budget))
    }

    case r do
      %{plugin: plugin, goodbase_commit: commit} when is_binary(plugin) ->
        commit!(commit)
        Map.merge(entry, %{"plugin" => plugin, "goodbase_commit" => commit})

      _ ->
        entry
    end
  end

  defp entry!(other),
    do: raise(ArgumentError, "result #{inspect(other)} needs unit, outcome and status")

  defp plugin!(%{id: id, state: state} = p)
       when is_binary(id) and is_map_key(@plugin_states, state) do
    commit = Map.get(p, :goodbase_commit)
    if commit, do: commit!(commit)
    print = Map.get(p, :fingerprint)

    unless is_nil(print) or is_binary(print),
      do: raise(ArgumentError, "plugin #{id} fingerprint #{inspect(print)} is not a string")

    %{"id" => id, "state" => state, "goodbase_commit" => commit, "fingerprint" => print}
  end

  defp plugin!(%{id: id, state: state} = p) when is_binary(id) and is_atom(state) do
    if state in Map.values(@plugin_states),
      do: plugin!(%{p | state: Atom.to_string(state)}),
      else: raise(ArgumentError, "plugin #{id} state #{inspect(state)} is unknown")
  end

  defp plugin!(other),
    do: raise(ArgumentError, "plugin #{inspect(other)} needs id and state")

  defp count!(n) when is_nil(n) or (is_integer(n) and n >= 0), do: n

  defp count!(n),
    do: raise(ArgumentError, "query counts must be non-negative integers, got #{inspect(n)}")

  defp combine(entries) do
    entries
    |> Enum.group_by(&{&1["unit"], &1["outcome"], &1["plugin"]})
    |> Enum.map(fn {_, group} ->
      status =
        Enum.find(["failed", "passed", "not_run"], fn s ->
          Enum.any?(group, &(&1["status"] == s))
        end)

      group
      |> Enum.filter(&(&1["status"] == status))
      |> Enum.max_by(&(&1["queries"] || -1))
    end)
    |> Enum.sort_by(&{&1["unit"], &1["outcome"]})
  end

  defp decode(body, commit, partial) do
    with {:ok, %{"format" => @format, "commit" => ^commit, "partial" => ^partial} = map} <-
           Jason.decode(body),
         run_at when is_binary(run_at) <- map["run_at"],
         {:ok, run_at, _} <- DateTime.from_iso8601(run_at),
         results when is_list(results) <- map["results"],
         {:ok, results} <- results(results),
         apps when is_list(apps) <- Map.get(map, "apps", []),
         true <- Enum.all?(apps, &is_binary/1),
         plugins when is_list(plugins) <- Map.get(map, "plugins", []),
         {:ok, plugins} <- plugins(plugins) do
      {:ok,
       %{
         commit: commit,
         run_at: run_at,
         partial: partial,
         apps: apps,
         plugins: plugins,
         results: results
       }}
    else
      _ -> {:error, {:invalid, file(commit, partial)}}
    end
  end

  defp results(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case result(entry) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      :error -> :error
    end
  end

  defp result(%{"unit" => unit, "outcome" => outcome, "status" => status} = entry)
       when is_binary(unit) and is_map_key(@outcomes, outcome) and is_map_key(@statuses, status) do
    queries = entry["queries"]
    budget = entry["budget"]
    plugin = entry["plugin"]
    commit = entry["goodbase_commit"]

    if count?(queries) and count?(budget) and
         ((plugin == nil and commit == nil) or (is_binary(plugin) and commit?(commit))),
       do:
         {:ok,
          %{
            unit: unit,
            outcome: @outcomes[outcome],
            status: @statuses[status],
            queries: queries,
            budget: budget,
            plugin: plugin,
            goodbase_commit: commit
          }},
       else: :error
  end

  defp result(_), do: :error

  defp plugins(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn
      %{"id" => id, "state" => state} = p, {:ok, acc}
      when is_binary(id) and is_map_key(@plugin_states, state) ->
        commit = p["goodbase_commit"]
        print = p["fingerprint"]

        if (commit == nil or commit?(commit)) and (print == nil or is_binary(print)),
          do:
            {:cont,
             {:ok,
              [
                %{
                  id: id,
                  state: @plugin_states[state],
                  goodbase_commit: commit,
                  fingerprint: print
                }
                | acc
              ]}},
          else: {:halt, :error}

      _, _ ->
        {:halt, :error}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      :error -> :error
    end
  end

  defp commit?(commit), do: is_binary(commit) and Regex.match?(@commit, commit)

  defp count?(n), do: is_nil(n) or (is_integer(n) and n >= 0)
end
