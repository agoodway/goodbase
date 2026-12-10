defmodule GoodBaseWeb.ViewState do
  @moduledoc """
  The URL state of a list page with saved views (`GoodBase.Views`), as pure
  functions of the page type (`GoodBase.Views.Page`) and the URL's
  parameters, so the page's LiveView only reads, assigns and patches.

  A view is a built-in view (`{:built_in, key}`, declared by the page) or a
  saved one (`{:saved, id}`). The URL holds:

    * `view` - a built-in key or a saved view's id; left out for the
      page's first built-in view
    * `edited=1` - the view is modified, and the URL holds its full filters
    * the filter parameters (`c:GoodBase.Views.Page.filters/0`)
    * `cols=a,b,c` and `sort=field.dir` - only where they differ from the
      view

  An unmodified view's URL names only the view, so it can be shared and
  follows later changes to the view. A modified one carries the whole
  state, so it can be shared too. A state equal to its view is its plain
  URL again.

  Without `edited`, filter parameters in the URL replace the view's
  filters, and `cols` and `sort` replace its columns and order: a
  hand-written `?status=eq.open` works.

  Nothing from the URL is trusted. Unknown filters, values the page doesn't
  allow, unknown columns and orders, and a view that is not a built-in key
  or a saved view the member sees are left out or replaced, and `replace`
  holds the URL to show instead (with `replace_url`, not a new history
  entry). Parameters the state doesn't own pass through unchanged.
  """

  alias GoodBase.Views.{Definition, Param}

  @type view :: {:built_in, String.t()} | {:saved, Ecto.UUID.t()}
  @type params :: %{String.t() => String.t()}
  @type definition :: GoodBase.Views.Page.definition()

  @typedoc """
  A loaded saved view's definition and what loading left out of it, or
  `:error` when the member sees no such view.
  """
  @type fetch :: (Ecto.UUID.t() -> {:ok, definition(), GoodBase.Views.Page.dropped()} | :error)

  @typedoc """
  The page's state: its view and that view's `definition`, the `filters`,
  `columns` and `sort` the list shows, whether they differ from the view
  (`modified?`), what loading the saved view left out (`dropped`, or nil),
  `notices` (`:view_missing` when the URL named a view the member doesn't
  see), the URL's canonical parameters (`params`) and the URL to show in
  place of the current one (`replace`), if any.
  """
  @type t :: %{
          view: view(),
          definition: definition(),
          filters: params(),
          columns: [String.t()],
          sort: String.t(),
          modified?: boolean(),
          dropped: GoodBase.Views.Page.dropped() | nil,
          notices: [atom()],
          params: params(),
          replace: params() | nil
        }

  @own ~w(view edited cols sort)

  @doc """
  The state of `page` from the URL's `params`. `fetch` loads a saved view
  the URL names (usually `GoodBase.Views.get_view/3` then `resolve/2`).
  """
  @spec load(module(), map(), fetch()) :: t()
  def load(page, params, fetch) when is_map(params) do
    {view, definition, dropped, notices} = base(page, params["view"], fetch)
    edited? = params["edited"] == "1"
    url_filters = url_filters(page, params)
    filter_keys = Enum.map(page.filters(), &elem(&1, 0))
    any_filter? = Enum.any?(filter_keys, &Map.has_key?(params, &1))

    filters = if edited? or any_filter?, do: url_filters, else: definition.filters

    columns =
      case params["cols"] do
        cols when is_binary(cols) ->
          cols |> String.split(",") |> then(&Definition.tolerate_columns(page, &1)) |> elem(0)

        _absent ->
          definition.columns
      end

    sort = if params["sort"] in page.sorts(), do: params["sort"], else: definition.sort

    state = %{
      view: view,
      definition: definition,
      filters: filters,
      columns: columns,
      sort: sort,
      modified?: false,
      dropped: dropped,
      notices: notices,
      params: %{},
      replace: nil
    }

    state = canonical(page, state, passthrough(page, params))
    %{state | replace: if(state.params != params, do: state.params)}
  end

  @doc """
  The URL parameters after a change to `state`:

    * `filters: params` - the filters (from LiveFilter's parameters)
    * `columns: [key]` - the columns, repaired like a URL's
    * `sort: \"field.dir\"` - the order, when the page has it
    * `view: view` - another view, unmodified
    * `reset: true` - the current view, unmodified
  """
  @spec params(module(), t(), keyword()) :: params()
  def params(page, state, [{:view, view}]),
    do: view_params(page, view, passthrough(page, state.params))

  def params(page, state, reset: true),
    do: view_params(page, state.view, passthrough(page, state.params))

  def params(page, state, changes) do
    state =
      Enum.reduce(changes, state, fn
        {:filters, filters}, state ->
          %{state | filters: page |> url_filters(filters) |> Map.new()}

        {:columns, columns}, state ->
          %{state | columns: page |> Definition.tolerate_columns(columns) |> elem(0)}

        {:sort, sort}, state ->
          if sort in page.sorts(), do: %{state | sort: sort}, else: state
      end)

    canonical(page, state, passthrough(page, state.params)).params
  end

  @doc "What Save and Save as store: the state's filters, columns and order."
  @spec definition(t()) :: definition()
  def definition(state), do: %{filters: state.filters, columns: state.columns, sort: state.sort}

  @doc "The `{direction, patch params}` of a column header for `field`'s order (see `<.table>`)."
  @spec sort_link(module(), t(), String.t()) :: {:asc | :desc | nil, params()} | nil
  def sort_link(page, state, field) do
    sorts = page.sorts()
    direction = direction(state.sort, field)
    next = next_sort(direction, field, sorts)

    cond do
      next in sorts -> {direction, params(page, state, sort: next)}
      direction != nil -> {direction, state.params}
      true -> nil
    end
  end

  defp direction(sort, field) do
    case String.split(sort, ".") do
      [^field, "asc"] -> :asc
      [^field, "desc"] -> :desc
      _other -> nil
    end
  end

  defp next_sort(:asc, field, _sorts), do: field <> ".desc"
  defp next_sort(:desc, field, _sorts), do: field <> ".asc"

  defp next_sort(nil, field, sorts),
    do: Enum.find([field <> ".asc", field <> ".desc"], &(&1 in sorts))

  defp base(page, view_param, fetch) do
    [default | _] = built_ins = page.built_in_views()

    case Enum.find(built_ins, &(&1.key == view_param)) do
      %{} = built_in ->
        {{:built_in, built_in.key}, built_in_definition(built_in), nil, []}

      nil ->
        with id when is_binary(id) <- view_param,
             {:ok, id} <- Ecto.UUID.cast(id),
             {:ok, definition, dropped} <- fetch.(id) do
          {{:saved, id}, definition, dropped, []}
        else
          nil ->
            {{:built_in, default.key}, built_in_definition(default), nil, []}

          _missing ->
            {{:built_in, default.key}, built_in_definition(default), nil, [:view_missing]}
        end
    end
  end

  defp built_in_definition(view), do: Map.take(view, [:filters, :columns, :sort])

  defp url_filters(page, params) do
    allow = page.filters()
    for {key, value} <- params, Param.allowed?(allow, key, value), into: %{}, do: {key, value}
  end

  # Parameters the state doesn't own: neither ours nor a filter's.
  defp passthrough(page, params) do
    owned = @own ++ Enum.map(page.filters(), &elem(&1, 0))
    Map.filter(params, fn {key, value} -> is_binary(value) and key not in owned end)
  end

  defp canonical(page, state, passthrough) do
    definition = state.definition
    filters_changed? = state.filters != definition.filters
    columns_changed? = state.columns != definition.columns
    sort_changed? = state.sort != definition.sort
    modified? = filters_changed? or columns_changed? or sort_changed?

    params =
      if modified? do
        page
        |> view_params(state.view, passthrough)
        |> Map.put("edited", "1")
        |> Map.merge(state.filters)
        |> put_if(columns_changed?, "cols", Enum.join(state.columns, ","))
        |> put_if(sort_changed?, "sort", state.sort)
      else
        view_params(page, state.view, passthrough)
      end

    %{state | modified?: modified?, params: params}
  end

  defp view_params(page, {:built_in, key}, passthrough) do
    if key == hd(page.built_in_views()).key,
      do: passthrough,
      else: Map.put(passthrough, "view", key)
  end

  defp view_params(_page, {:saved, id}, passthrough), do: Map.put(passthrough, "view", id)

  defp put_if(params, true, key, value), do: Map.put(params, key, value)
  defp put_if(params, false, _key, _value), do: params
end
