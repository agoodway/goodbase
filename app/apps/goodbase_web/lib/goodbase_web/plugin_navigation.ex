defmodule GoodBaseWeb.PluginNavigation do
  @moduledoc "Account sidebar contributions from installed browser plugins."
  alias GoodBase.Accounts.Scope
  alias GoodBase.Plugins.{Access, Registration}

  @doc "Checks optional presentation metadata without interning package strings."
  def valid?(%{key: key, options: opts}) do
    Enum.all?(opts, fn
      {:item, id} -> is_atom(id) and id not in [nil, true, false] and to_string(id) == key
      {:section, id} -> is_atom(id) and id not in [nil, true, false]
      {:policy, _} -> true
      {:permission, nil} -> is_map(opts) and Map.has_key?(opts, :policy)
      {:hide_while_impersonating, v} -> is_boolean(v)
      {:order, n} -> is_integer(n)
      {_, s} -> is_binary(s) and s != ""
    end)
  end

  @doc "Installation plugins can supply defaults for named dashboard items."
  def configurable?(catalog, row) do
    match?(%{activation: :installation}, catalog.by_id[row.plugin_id]) and
      Map.has_key?(row.options, :section) and Map.has_key?(row.options, :item)
  end

  @doc """
  Merge named defaults before the host resolves visibility and account paths.
  `member` comes from `GoodBaseWeb.PluginHost.member/2`. Without one, every
  plugin default is hidden.
  """
  def dashboard_nav(host, member) do
    catalog = GoodBase.Plugins.current()

    defaults =
      Registration.list(catalog, :navigation)
      |> Enum.filter(&configurable?(catalog, &1))
      |> Enum.sort_by(&{&1.options.section, &1.plugin_id, &1.options[:order] || 0, &1.key})
      |> Enum.chunk_by(& &1.options.section)
      |> Enum.map(fn [row | _] = rows ->
        items = for r <- rows, do: {r.options.item, default_item(r, member)}
        {row.options.section, [label: row.options[:section_label] || row.plugin_id, items: items]}
      end)

    Keyword.merge(host, defaults, &merge/3)
  end

  defp default_item(row, member),
    do: if(visible?(row, member), do: item_options(row), else: false)

  defp visible?(_, nil), do: false

  defp visible?(row, member) do
    hidden =
      row.options[:hide_while_impersonating] == true and
        Scope.impersonating?(member.scope)

    not hidden and Access.visible?(member, row)
  end

  defp merge(_, _, false), do: false

  defp merge(_, overrides, defaults) when is_list(overrides) and is_list(defaults) do
    if Keyword.keyword?(overrides),
      do: Keyword.merge(overrides, defaults, &merge/3),
      else: overrides
  end

  defp merge(_, override, _), do: override

  @doc "Only expose destinations authorized for this account."
  def sections(nil, _), do: []

  def sections(member, account) do
    catalog = GoodBase.Plugins.current()

    Registration.list(catalog, :navigation)
    |> Enum.reject(&configurable?(catalog, &1))
    |> Enum.filter(&visible?(&1, member))
    |> Enum.sort_by(&{&1.plugin_id, &1.options[:section], &1.options[:order] || 0, &1.key})
    |> Enum.chunk_by(&{&1.plugin_id, &1.options[:section]})
    |> Enum.map(fn [row | _] = rows ->
      {row.options[:section] || row.plugin_id, row.options[:section_label] || row.plugin_id,
       Enum.map(rows, &item(&1, account))}
    end)
  end

  defp item(row, account) do
    opts = item_options(row)

    {row.options[:item] || row.key,
     Keyword.put(opts, :href, String.replace(opts[:path], ":account_slug", account.slug))}
  end

  defp item_options(row) do
    opts = row.options

    [
      label: opts[:label] || Phoenix.Naming.humanize(row.key),
      icon: opts[:icon] || "hero-square-3-stack-3d",
      permission: opts.permission,
      hide_while_impersonating: opts[:hide_while_impersonating] == true,
      path: opts.path
    ]
  end
end
