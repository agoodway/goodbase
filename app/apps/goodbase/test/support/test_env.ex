defmodule GoodBase.TestEnv do
  @moduledoc """
  Helpers for modifying Application environment safely across umbrella test
  suites without clobbering sibling apps' configuration.
  """

  alias Ecto.Adapters.SQL.Sandbox
  alias ExUnit.Callbacks

  @host_plugins {__MODULE__, :host_plugins}

  @doc """
  Clears host-admitted `:extra_plugins` for the duration of a test suite and
  restores them in `ExUnit.after_suite/1`, so core and staying-platform suites
  assert against a clean host baseline regardless of which plugins are selected.
  `with_host_plugins/1` still reads the plugins the host installed.
  """
  @spec isolate_host_plugins() :: :ok
  def isolate_host_plugins do
    plugins = Application.get_env(:goodbase, :extra_plugins, [])

    if plugins != [] do
      runtime = GoodBase.Hooks.runtime()
      :persistent_term.put(@host_plugins, runtime.plugins)
      Application.put_env(:goodbase, :extra_plugins, [])

      ExUnit.after_suite(fn _ ->
        Application.put_env(:goodbase, :extra_plugins, plugins)
        :persistent_term.put(GoodBase.Hooks, runtime)
      end)

      Sandbox.unboxed_run(GoodBase.Repo, &GoodBase.Hooks.validate!/0)
    end

    :ok
  end

  @doc """
  Runs `fun` in this process against the plugins the host installed before
  `isolate_host_plugins/0` cleared them, such as for checks of the catalog the
  product ships. Other processes stay isolated.
  """
  @spec with_host_plugins((-> result)) :: result when result: term()
  def with_host_plugins(fun) do
    case :persistent_term.get(@host_plugins, nil) do
      nil -> fun.()
      plugins -> GoodBase.Plugins.with_candidate(plugins, fun)
    end
  end

  @doc """
  Deep-merges keyword `entries` into `Application.get_env(app, key, [])` without
  overwriting sibling keys set by other umbrella apps.
  """
  @spec merge_keyword_env(atom(), atom(), keyword()) :: :ok
  def merge_keyword_env(app, key, entries)
      when is_atom(app) and is_atom(key) and is_list(entries) do
    current = Application.get_env(app, key, [])

    merged =
      if Keyword.keyword?(current) and Keyword.keyword?(entries) do
        Config.Reader.merge([{app, [{key, current}]}], [{app, [{key, entries}]}])[app][key]
      else
        entries
      end

    Application.put_env(app, key, merged)
  end

  @doc """
  Sets `Application.put_env(app, key, value)` for the current test and restores
  the previous value (or deletes the key if it was unset) in `on_exit/1`.
  """
  @spec put_env_on_exit(atom(), atom(), term()) :: :ok
  def put_env_on_exit(app, key, value) when is_atom(app) and is_atom(key) do
    original = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    Callbacks.on_exit(fn ->
      case original do
        {:ok, prev} -> Application.put_env(app, key, prev)
        :error -> Application.delete_env(app, key)
      end
    end)

    :ok
  end
end
