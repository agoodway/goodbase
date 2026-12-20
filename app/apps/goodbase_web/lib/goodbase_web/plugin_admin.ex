defmodule GoodBaseWeb.PluginAdmin do
  @moduledoc "Installation menu defaults. Host entries retain their order and override by key."
  alias GoodBase.Plugins.Registration
  alias GoodBaseWeb.RouterRegistry

  @doc "Require one concrete GET destination owned by the same package."
  def validate_catalog!(catalog) do
    for {menu, kind} <- [admin_navigation: :admin_router, user_menu: :public_router] do
      validate_links!(catalog, menu, kind)
    end
  end

  defp validate_links!(catalog, menu, kind) do
    rows = Registration.list(catalog, menu)
    keys = Enum.map(rows, &identity/1)
    if Enum.uniq(keys) != keys, do: raise(ArgumentError, "duplicate #{menu} item")

    for row <- rows do
      unless Enum.any?(Registration.list(catalog, kind), &destination?(&1, row)),
        do: raise(ArgumentError, "#{row.plugin_id}.#{menu}.path")
    end
  end

  defp identity(%{kind: :user_menu, key: key}), do: key
  defp identity(%{options: opts}), do: {opts[:group], opts.item}

  defp destination?(router, row) do
    router.plugin_id == row.plugin_id and
      Enum.any?(
        router.options.module.__routes__(),
        &(&1.verb == :get and &1.path == row.options.path)
      )
  end

  @doc "Merge direct links and grouped links into the configured admin menu."
  def entries(host) do
    Enum.reduce(active(:admin_navigation), host, &add_entry/2)
  end

  defp add_entry(%{options: opts}, entries) do
    link = [label: opts.label, path: opts.path]

    case opts[:group] do
      nil ->
        merge_item(entries, opts.item, link)

      group ->
        update(entries, group, [label: Phoenix.Naming.humanize(group)], fn config ->
          update(config, :items, [], &merge_item(&1, opts.item, link))
        end)
    end
  end

  @doc "User menu keys stay strings unless the host already declares the corresponding atom."
  def user_menu(host) do
    entries = if is_list(host), do: host, else: []
    Enum.reduce(active(:user_menu), entries, &add_user/2)
  end

  defp add_user(row, entries) do
    opts = row.options

    link = [
      label: opts.label,
      path: opts.path,
      icon: "hero-puzzle-piece-mini",
      hide_while_impersonating: opts.hide_while_impersonating
    ]

    key =
      Enum.find_value(entries, row.key, fn
        {key, _} when is_atom(key) -> if Atom.to_string(key) == row.key, do: key
        _ -> nil
      end)

    merge_item(entries, key, link)
  end

  defp active(kind),
    do: Enum.filter(RouterRegistry.registrations(kind), &RouterRegistry.installation/1)

  defp merge_item(entries, key, defaults),
    do: update(entries, key, [], &Keyword.merge(defaults, &1))

  defp update(entries, key, default, fun) do
    case List.keyfind(entries, key, 0) do
      nil ->
        entries ++ [{key, fun.(default)}]

      {_, value} ->
        if Keyword.keyword?(value),
          do: List.keyreplace(entries, key, 0, {key, fun.(value)}),
          else: entries
    end
  end
end
