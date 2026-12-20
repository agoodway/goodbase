defmodule GoodBase.Seeds do
  @moduledoc """
  Discovers and runs sibling umbrella app seed modules and seed scripts after
  Goodbase's own `priv/repo/seeds.exs` finishes.

  Seed modules implement `run/0` and are registered via keyword-merged
  `config :goodbase, :extra_seeds` (`key: false` removes an entry; values may
  be a single module or list of modules) or
  `config :goodbase, GoodBase.Seeds, modules: [MyApp.Seeds]`.

  Any loaded sibling app (other than `:goodbase`) that lists `GoodBase.Repo` in
  its `:ecto_repos` env and ships a `priv/repo/seeds.exs` file is also
  auto-discovered and evaluated in sorted app-name order.
  """

  @app :goodbase

  @doc """
  Returns the ordered, deduplicated list of configured seed modules from
  `:extra_seeds` and `config :goodbase, GoodBase.Seeds, modules: [...]`.
  """
  @spec seed_modules() :: [module()]
  def seed_modules do
    extra =
      @app
      |> Application.get_env(:extra_seeds, [])
      |> extract_extra_modules()

    configured =
      @app
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:modules, [])
      |> List.wrap()
      |> Enum.reject(&(&1 in [nil, false]))

    Enum.uniq(extra ++ configured)
  end

  @doc """
  Returns `priv/repo/seeds.exs` paths for loaded non-`:goodbase` apps that
  list `GoodBase.Repo` in `:ecto_repos`, sorted by app name.

  Pass `apps: [...]` to restrict discovery to a specific list of app atoms.
  """
  @spec discovered_seed_files(keyword()) :: [String.t()]
  def discovered_seed_files(opts \\ []) do
    allowed_apps = Keyword.get(opts, :apps)

    apps =
      for {app, _description, _version} <- Application.loaded_applications(),
          app != @app,
          is_nil(allowed_apps) or app in allowed_apps,
          GoodBase.Repo in Application.get_env(app, :ecto_repos, []),
          do: app

    for app <- Enum.sort(apps),
        priv_dir <- priv_dirs(app),
        path = Path.join(priv_dir, "repo/seeds.exs"),
        File.regular?(path),
        do: path
  end

  @doc """
  Runs all configured seed modules (`mod.run/0`) followed by auto-discovered
  sibling `priv/repo/seeds.exs` scripts.

  Accepts the same `:apps` option as `discovered_seed_files/1`.
  """
  @spec run_user_seeds(keyword()) :: :ok
  def run_user_seeds(opts \\ []) do
    Enum.each(seed_modules(), &run_seed_module!/1)
    Enum.each(discovered_seed_files(opts), &Code.eval_file/1)
    :ok
  end

  defp run_seed_module!(mod) do
    unless is_atom(mod) and Code.ensure_loaded?(mod) and function_exported?(mod, :run, 0) do
      raise ArgumentError, "seed module #{inspect(mod)} must export run/0"
    end

    case mod.run() do
      :error ->
        raise "Seed module #{inspect(mod)}.run/0 failed"

      {:error, reason} ->
        raise "Seed module #{inspect(mod)}.run/0 failed: #{inspect(reason)}"

      _other ->
        :ok
    end
  end

  defp extract_extra_modules(entries) when is_list(entries) do
    entries
    |> Keyword.values()
    |> Enum.flat_map(fn
      val when val in [nil, false] -> []
      list when is_list(list) -> Enum.reject(list, &(&1 in [nil, false]))
      mod when is_atom(mod) -> [mod]
      other -> raise ArgumentError, "invalid :extra_seeds entry: #{inspect(other)}"
    end)
  end

  defp extract_extra_modules(other) do
    raise ArgumentError, "expected :extra_seeds to be a keyword list, got: #{inspect(other)}"
  end

  defp priv_dirs(app) do
    case :code.priv_dir(app) do
      {:error, _} -> []
      dir -> [to_string(dir)]
    end
  end
end
