defmodule Mix.Tasks.Goodbase.Plugins.Check do
  @moduledoc """
  Validates plugin admission and committed migration history from the umbrella root.

  Loads runtime config first, so host settings in `config/user_app.runtime.exs`,
  such as dashboard navigation, take part in conflict checks. In `prod` that
  needs the same environment variables as `config/runtime.exs`.
  """
  use Mix.Task
  alias GoodBase.Plugins.{Deployment, History}
  alias GoodBase.Repo
  @shortdoc "Validate plugins and print the release fingerprint"
  @requirements ["app.config"]

  @impl true
  def run([]), do: Mix.shell().info(plan!(nil, nil).fingerprint)

  @doc "Returns the same validated installation used for release verification."
  defdelegate catalog!(), to: Deployment

  @doc """
  Resolves existing `priv/repo/migrations` directories across all active
  umbrella apps and dependency apps configured with `GoodBase.Repo` in
  `:ecto_repos` (plus admitted plugin apps), with `:goodbase` first.
  """
  @spec migration_paths() :: [String.t()]
  def migration_paths do
    app_roots = source_roots()

    apps =
      app_roots
      |> Map.keys()
      |> Enum.filter(fn app ->
        app == :goodbase or
          Map.has_key?(Mix.Project.apps_paths() || %{}, app) or
          Repo in Application.get_env(app, :ecto_repos, []) or
          admitted_app?(app)
      end)

    {first, rest} = Enum.split_with(apps, &(&1 == :goodbase))

    for app <- first ++ Enum.sort(rest),
        dir = Path.join(Map.fetch!(app_roots, app), "priv/repo/migrations"),
        File.dir?(dir),
        uniq: true,
        do: dir
  end

  @doc "Builds a source-tree plan for checking or generation."
  def plan!(id, destination) do
    roots = source_roots()
    catalog = catalog!()
    paths = Map.new(roots, fn {app, dir} -> {app, Path.join(dir, "priv/repo/migrations")} end)

    owners =
      Map.filter(paths, fn {app, _} -> Repo in Application.get_env(app, :ecto_repos, []) end)

    validate_owner!(catalog, id, destination, owners)

    if Repo in Keyword.get(
         Application.get_env(:goodbase, GoodBase.Release, []),
         :exclude_repos,
         []
       ) and (catalog.retained != [] or Enum.any?(catalog.by_id, fn {_, p} -> p.schema end)),
       do: Mix.raise("excluded plugin repo")

    History.check!(catalog, Enum.uniq(migration_paths() ++ Map.values(owners)), owners, id)
  end

  defp source_roots do
    apps = Mix.Project.apps_paths() || Mix.raise("run from the umbrella root")
    Map.merge(Mix.Project.deps_paths(), apps)
  end

  defp admitted_app?(app) do
    GoodBase.DomainExtensions.entries(GoodBase.Plugins, :admitted, :extra_plugins)
    |> Enum.any?(&match?(%{app: ^app}, &1))
  end

  defp validate_owner!(catalog, id, destination, owners) do
    if is_binary(id) do
      p = catalog.by_id[id]

      unless p && p.schema && to_string(p.owner) == destination && Map.has_key?(owners, p.owner),
        do: Mix.raise("expected admitted SQL plugin and active downstream owner")
    end
  end
end
