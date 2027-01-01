defmodule GoodBase.UmbrellaApps do
  @moduledoc """
  Resolves which child apps in `apps/` are active for this umbrella.

  A downstream product scopes the umbrella without editing upstream files or
  deleting app directories by adding an unshipped `app/user_apps.exs` file that
  returns a keyword list:

      # Exclude optional upstream apps you do not use:
      [exclude: [:goodbase_webhooks, :goodbase_issues]]

      # Or list the active apps explicitly:
      [only: [:goodbase, :goodbase_web, :my_app]]

      # Turn on an opt-in upstream app, such as `:goodbase_cdc`:
      [include: [:goodbase_cdc]]

      # Combine both to turn on opt-in apps and drop optional ones:
      [include: [:goodbase_payments], exclude: [:goodbase_support]]

  Opt-in apps stay inactive unless selected with `:include` or `:only`.
  `:only` cannot be combined with the other keys, and an app cannot be in
  both `:include` and `:exclude`.

  Environment variables override `user_apps.exs` for one-off commands or CI:

    * `GOODBASE_APPS=all` enables every app under `apps/`
    * `GOODBASE_APPS=goodbase,goodbase_web,my_app` acts like `[only: ...]`
    * `GOODBASE_EXCLUDE_APPS=goodbase_webhooks,goodbase_support` acts like `[exclude: ...]`

  The core apps (`:goodbase` and `:goodbase_web`) are always required.
  """

  @required_apps [:goodbase, :goodbase_web]
  @upstream_apps ~w(
    goodbase
    goodbase_web
    goodbase_issues
    goodbase_runtime
    goodbase_support
    goodbase_analytics
    goodbase_webhooks
    goodbase_realtime
    goodbase_search
    goodbase_cdc
    goodbase_observability
    goodbase_payments
  )a
  @opt_in [:goodbase_cdc, :goodbase_observability, :goodbase_payments]
  @allowed_keys [:only, :exclude, :include]

  @doc "Returns the upstream Goodbase umbrella app atoms."
  @spec upstream_apps() :: [atom()]
  def upstream_apps, do: @upstream_apps

  @doc "Returns the opt-in upstream umbrella app atoms."
  @spec opt_in_apps() :: [atom()]
  def opt_in_apps, do: @opt_in

  @doc "Returns every umbrella app found under `apps/*/mix.exs`, sorted."
  @spec all_apps(Path.t()) :: [atom()]
  def all_apps(umbrella_root) do
    umbrella_root
    |> Path.join("apps/*/mix.exs")
    |> Path.wildcard()
    |> Enum.map(fn path ->
      path |> Path.dirname() |> Path.basename() |> String.to_atom()
    end)
    |> Enum.sort()
  end

  @doc "Returns the active umbrella apps, applying env overrides or `user_apps.exs`."
  @spec active_apps(Path.t(), keyword()) :: [atom()]
  def active_apps(umbrella_root, opts \\ []) do
    all = all_apps(umbrella_root)

    case read_env_selection(all, opts) do
      {:ok, apps} -> apps
      :none -> read_file_selection(umbrella_root, all, opts)
    end
  end

  @doc "Returns relative paths (`apps/<app>`) for the active umbrella apps, sorted."
  @spec active_app_paths(Path.t(), keyword()) :: [String.t()]
  def active_app_paths(umbrella_root, opts \\ []) do
    umbrella_root
    |> active_apps(opts)
    |> Enum.map(&"apps/#{&1}")
  end

  @doc "Returns `true` when one or more apps on disk are excluded from the umbrella."
  @spec scoped?(Path.t(), keyword()) :: boolean()
  def scoped?(umbrella_root, opts \\ []) do
    active_apps(umbrella_root, opts) != all_apps(umbrella_root)
  end

  defp read_env_selection(all, opts) do
    only_raw = get_env(opts, "GOODBASE_APPS")
    exclude_raw = get_env(opts, "GOODBASE_EXCLUDE_APPS")

    cond do
      only_raw != nil and exclude_raw != nil ->
        raise ArgumentError, "set either GOODBASE_APPS or GOODBASE_EXCLUDE_APPS, not both"

      only_raw != nil ->
        if String.downcase(only_raw) == "all" do
          {:ok, all}
        else
          apps = parse_env_apps!(only_raw, all, "GOODBASE_APPS")
          {:ok, resolve!(all, [only: apps], "GOODBASE_APPS")}
        end

      exclude_raw != nil ->
        apps = parse_env_apps!(exclude_raw, all, "GOODBASE_EXCLUDE_APPS")
        {:ok, resolve!(all, [exclude: apps], "GOODBASE_EXCLUDE_APPS")}

      true ->
        :none
    end
  end

  defp get_env(opts, name) do
    raw =
      case Keyword.get(opts, :env) do
        nil -> System.get_env(name)
        env when is_map(env) -> Map.get(env, name)
        fun when is_function(fun, 1) -> fun.(name)
      end

    case raw do
      nil ->
        nil

      value ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end
    end
  end

  defp parse_env_apps!(raw, all, source) do
    known = Map.new(all, &{Atom.to_string(&1), &1})

    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn name ->
      case Map.fetch(known, name) do
        {:ok, app} ->
          app

        :error ->
          raise ArgumentError,
                "unknown app #{inspect(name)} in #{source}; available apps: #{inspect(all)}"
      end
    end)
  end

  defp read_file_selection(umbrella_root, all, opts) do
    path = Keyword.get(opts, :file, Path.join(umbrella_root, "user_apps.exs"))

    if File.exists?(path) do
      {selection, _binding} = Code.eval_file(path)
      resolve!(all, selection, path)
    else
      all -- @opt_in
    end
  end

  defp resolve!(all, selection, source) do
    unless Keyword.keyword?(selection) do
      raise ArgumentError,
            "#{source} must return a keyword list with :include, :only or :exclude, got: #{inspect(selection)}"
    end

    case Keyword.keys(selection) -- @allowed_keys do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown key(s) #{inspect(unknown)} in #{source}; expected :include, :only or :exclude"
    end

    if Keyword.has_key?(selection, :only) and length(selection) > 1 do
      raise ArgumentError, "#{source} cannot combine :only with :include or :exclude"
    end

    case Enum.uniq(Keyword.keys(selection)) -- Keyword.keys(selection) do
      [] -> :ok
      _ -> raise ArgumentError, "#{source} repeats a selection key: #{inspect(selection)}"
    end

    if Keyword.has_key?(selection, :only) do
      only = validate_app_list!(Keyword.fetch!(selection, :only), all, :only, source)
      missing_required = @required_apps -- only

      if missing_required != [] do
        raise ArgumentError,
              "#{source} :only must include required app(s): #{inspect(missing_required)}"
      end

      Enum.filter(all, &(&1 in only))
    else
      included = validate_app_list!(Keyword.get(selection, :include, []), all, :include, source)
      excluded = validate_app_list!(Keyword.get(selection, :exclude, []), all, :exclude, source)
      forbidden = Enum.filter(@required_apps, &(&1 in excluded))

      if forbidden != [] do
        raise ArgumentError,
              "#{source} cannot exclude required app(s): #{inspect(forbidden)}"
      end

      case Enum.filter(included, &(&1 in excluded)) do
        [] ->
          :ok

        both ->
          raise ArgumentError,
                "#{source} lists #{inspect(both)} in both :include and :exclude; keep each app in one list"
      end

      (all -- (@opt_in -- included)) -- excluded
    end
  end

  defp validate_app_list!(apps, all, key, source) do
    unless is_list(apps) and Enum.all?(apps, &is_atom/1) do
      raise ArgumentError,
            "#{source} #{inspect(key)} must be a list of app atoms, got: #{inspect(apps)}"
    end

    case Enum.uniq(apps) -- all do
      [] ->
        Enum.uniq(apps)

      unknown ->
        raise ArgumentError,
              "unknown app(s) #{inspect(unknown)} in #{source} #{inspect(key)}; " <>
                "available apps: #{inspect(all)}"
    end
  end
end
