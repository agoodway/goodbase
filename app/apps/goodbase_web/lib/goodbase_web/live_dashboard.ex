defmodule GoodBaseWeb.LiveDashboard do
  @moduledoc """
  Resolves additional `Phoenix.LiveDashboard` pages configured via
  `config :goodbase_web, :extra_live_dashboard_pages`.

  Optional upstream apps and downstream products register pages under unique
  keyword keys so keyword merging composes without clobbering:

      config :goodbase_web, :extra_live_dashboard_pages,
        my_page: MyAppWeb.DashboardPage

  Setting a key to `false` or `nil` disables that page.
  """

  @owners Application.compile_env(:goodbase_web, :package_dashboard_pages, [])
  @pages Application.compile_env(:goodbase_web, :extra_live_dashboard_pages, [])

  @doc "Reject stale package mounts before either dashboard starts serving."
  def verify!(catalog) do
    verify!(catalog, @owners, @pages, Application.get_env(:goodbase, :active_apps, []))
  end

  @doc false
  def verify!(catalog, owners, pages, umbrella) do
    compiled = additional_pages(pages)

    for {key, {app, module}} <- owners, app not in umbrella do
      admitted = Enum.any?(catalog.by_id, fn {_, entry} -> entry.app == app end)
      expected = if admitted, do: module

      unless compiled[key] == expected and (not admitted or Code.ensure_loaded?(module)) do
        raise ArgumentError, "dashboard admission mismatch for #{key}; rebuild the host"
      end
    end

    :ok
  end

  @type page_spec :: module() | {module(), keyword()}

  @doc "Returns normalized `Phoenix.LiveDashboard` `:additional_pages` from application config."
  @spec additional_pages() :: [{atom(), page_spec()}]
  def additional_pages do
    :goodbase_web
    |> Application.get_env(:extra_live_dashboard_pages, [])
    |> additional_pages()
  end

  @doc "Normalizes a keyword list of LiveDashboard page specs, omitting disabled entries."
  @spec additional_pages(keyword()) :: [{atom(), page_spec()}]
  def additional_pages(entries) when is_list(entries) do
    entries
    |> Enum.reduce([], fn
      {key, disabled}, acc when is_atom(key) and disabled in [nil, false] ->
        Keyword.delete(acc, key)

      {key, mod}, acc when is_atom(key) and is_atom(mod) ->
        Keyword.put(acc, key, mod)

      {key, {mod, opts}}, acc when is_atom(key) and is_atom(mod) and is_list(opts) ->
        Keyword.put(acc, key, {mod, opts})

      other, _acc ->
        raise ArgumentError,
              "invalid :extra_live_dashboard_pages entry #{inspect(other)}; " <>
                "expected {atom, module | {module, keyword} | false | nil}"
    end)
    |> Enum.reverse()
  end
end
