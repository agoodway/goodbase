defmodule GoodBase.Views.Definition do
  @moduledoc """
  The page-generic rules for a saved view's definition (its filters,
  columns and order) against its page type (`GoodBase.Views.Page`).

    * `cast/4` validates strictly, for saving: `filters` must be a map of
      string keys to string values naming only the page's view-savable
      parameters (`GoodBase.Views.Param`), `columns` a list of 1 to 20
      distinct catalog keys holding the required columns, and `sort` one
      of the page's orders. Shapes are checked before any pattern or
      length. Errors name the setting in error (`filters`, `columns` or
      `sort`, and a filter by its parameter, also in the error's `filter`
      option), never a value or an unknown key.
    * `tolerate/2` drops, for loading, the filters, columns and order that
      the page no longer allows, and reports what it dropped.
    * `tolerate_columns/2` repairs a column list for loading (from a
      stored view or a URL): known columns only, each once, the required
      ones first, at most `max_columns/0`.
  """

  import Ecto.Changeset

  alias GoodBase.Views.{Page, Param}

  @max_columns 20

  @doc "20: a view with more columns fails on `columns`."
  @spec max_columns() :: pos_integer()
  def max_columns, do: @max_columns

  @doc """
  Validates the definition in `attrs` (`filters`, `columns` and `sort`,
  as atom or string keys) for `page` and puts it on `changeset`. With
  `required?` false (an update), an absent attribute keeps its value.
  """
  @spec cast(Ecto.Changeset.t(), module(), map(), boolean()) :: Ecto.Changeset.t()
  def cast(changeset, page, attrs, required?) do
    changeset
    |> cast_attr(:filters, attr(attrs, :filters), required?, &filters_errors(page, &1))
    |> cast_attr(:columns, attr(attrs, :columns), required?, &columns_errors(page, &1))
    |> cast_attr(:sort, attr(attrs, :sort), required?, &sort_errors(page, &1))
  end

  defp attr(attrs, key) when is_map(attrs) do
    case Map.fetch(attrs, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(attrs, Atom.to_string(key))
    end
  end

  defp attr(_attrs, _key), do: :error

  defp cast_attr(changeset, field, :error, true, _errors),
    do: add_error(changeset, field, "can't be blank", validation: :required)

  defp cast_attr(changeset, _field, :error, false, _errors), do: changeset

  defp cast_attr(changeset, field, {:ok, nil}, _required?, _errors),
    do: add_error(changeset, field, "can't be blank", validation: :required)

  defp cast_attr(changeset, field, {:ok, value}, _required?, errors) do
    case errors.(value) do
      [] -> put_change(changeset, field, value)
      messages -> Enum.reduce(messages, changeset, &add_message(&2, field, &1))
    end
  end

  defp add_message(changeset, field, {message, filter}),
    do: add_error(changeset, field, message, filter: filter)

  defp add_message(changeset, field, message), do: add_error(changeset, field, message)

  defp filters_errors(page, filters) when is_map(filters) do
    if Enum.all?(filters, fn {key, value} -> is_binary(key) and is_binary(value) end) do
      allow = Page.saved_params(page)

      {known, unknown} =
        Enum.split_with(filters, fn {key, _value} -> List.keymember?(allow, key, 0) end)

      invalid = for {key, value} <- known, not Param.allowed?(allow, key, value), do: key

      if(unknown != [], do: ["holds a filter views can't save"], else: []) ++
        Enum.map(Enum.sort(invalid), &{"has an invalid #{filter_name(&1)} filter", &1})
    else
      ["must map filter names to text values"]
    end
  end

  defp filters_errors(_page, _filters), do: ["must map filter names to text values"]

  @doc """
  A filter parameter as messages name it: without an `_id` or `_key`
  suffix (`role_id` is "role", `stage_key` "stage").
  """
  @spec filter_name(String.t()) :: String.t()
  def filter_name(param),
    do: param |> String.replace_suffix("_id", "") |> String.replace_suffix("_key", "")

  defp columns_errors(page, columns) when is_list(columns) and columns != [] do
    cond do
      not Enum.all?(columns, &is_binary/1) ->
        ["must be a list of column names"]

      length(columns) > @max_columns ->
        ["must be at most #{@max_columns} columns"]

      not Enum.all?(columns, &(&1 in page.columns())) ->
        ["holds a column this page doesn't have"]

      Enum.uniq(columns) != columns ->
        ["can't repeat a column"]

      not Enum.all?(page.required_columns(), &(&1 in columns)) ->
        ["must include #{Enum.join(page.required_columns(), ", ")}"]

      true ->
        []
    end
  end

  defp columns_errors(_page, _columns), do: ["must be a list of column names"]

  defp sort_errors(page, sort) do
    if is_binary(sort) and sort in page.sorts(), do: [], else: ["is not an order this page has"]
  end

  @doc """
  The definition with the filters, columns and order `page` no longer
  allows left out, and what was dropped: unknown filters and values are
  removed, columns are repaired by `tolerate_columns/2` (unknown ones
  reported as dropped, anything else, such as a repeated column, as
  `:columns` repaired), and an order the page does not have becomes the
  first of `page.sorts/0` (`:sort` repaired).
  """
  @spec tolerate(module(), map()) ::
          {GoodBase.Views.Page.definition(), GoodBase.Views.Page.dropped()}
  def tolerate(page, definition) do
    stored_filters = if is_map(definition[:filters]), do: definition[:filters], else: %{}
    stored_columns = if is_list(definition[:columns]), do: definition[:columns], else: []
    allow = Page.saved_params(page)

    {filters, dropped_filters} =
      Enum.reduce(stored_filters, {%{}, []}, fn {key, value}, {kept, dropped} ->
        if Param.allowed?(allow, key, value),
          do: {Map.put(kept, key, value), dropped},
          else: {kept, [key | dropped]}
      end)

    known? = &(is_binary(&1) and &1 in page.columns())
    {columns, _repaired?} = tolerate_columns(page, stored_columns)
    dropped_columns = Enum.filter(stored_columns, &(is_binary(&1) and not known?.(&1)))
    columns_repaired? = columns != Enum.filter(stored_columns, known?)
    sort_ok? = definition[:sort] in page.sorts()

    {%{
       filters: filters,
       columns: columns,
       sort: if(sort_ok?, do: definition[:sort], else: hd(page.sorts()))
     },
     %{
       filters: dropped_filters |> Enum.filter(&is_binary/1) |> Enum.sort(),
       columns: dropped_columns,
       repaired:
         if(columns_repaired?, do: [:columns], else: []) ++ if(sort_ok?, do: [], else: [:sort])
     }}
  end

  @doc """
  `columns` repaired for loading on `page`: catalog keys only, each once,
  the page's required columns first (in `required_columns/0` order), and
  at most `max_columns/0` of them. A list naming no known column at all
  becomes the page's default columns, required ones first. Returns `{columns, repaired?}`, `repaired?` true when
  anything was left out or moved.
  """
  @spec tolerate_columns(module(), term()) :: {[String.t()], boolean()}
  def tolerate_columns(page, columns) when is_list(columns) do
    required = page.required_columns()

    known =
      columns
      |> Enum.filter(&(is_binary(&1) and &1 in page.columns() and &1 not in required))
      |> Enum.uniq()

    repaired =
      if Enum.any?(columns, &(&1 in page.columns())),
        do: Enum.take(required ++ known, @max_columns),
        else: required ++ (page.default_columns() -- required)

    {repaired, repaired != columns}
  end

  def tolerate_columns(page, _columns), do: tolerate_columns(page, [])
end
