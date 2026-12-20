defmodule GoodBase.Views.Catalog do
  @moduledoc """
  The page types that support saved views: the upstream ones followed by
  any listed in `config :goodbase, GoodBase.Views, pages: [...]`. The
  configured list holds only a user app's own page types.

  Config is read on every call, as the other catalogs do, so the catalog
  works where no user app is started.
  """

  alias Ecto.Changeset
  alias GoodBase.Authorization.Catalog, as: PermissionCatalog
  alias GoodBase.CatalogContributions
  alias GoodBase.Views.Definition

  @upstream_pages [GoodBase.Views.Pages.Members]
  @key_format ~r/\A[a-z][a-z0-9_:]{0,62}\z/

  @doc "The upstream page types followed by the configured ones."
  @spec pages() :: [module()]
  def pages,
    do: @upstream_pages ++ legacy_pages() ++ CatalogContributions.entries("views.pages")

  defp legacy_pages, do: GoodBase.Extensions.entries(:extra_view_pages) ++ configured_pages()

  defp configured_pages do
    :goodbase
    |> Application.get_env(GoodBase.Views, [])
    |> Keyword.get(:pages, [])
  end

  @doc "The page type registered under `key`, or `:error`."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(pages(), &(&1.key() == key)) do
      nil -> :error
      page -> {:ok, page}
    end
  end

  def fetch(_key), do: :error

  @doc """
  Checks the catalog. Raises `ArgumentError` on a configured upstream page
  type, a module that is not a page type, a duplicate or malformed key, a
  permission outside the permission catalog, default or required columns
  outside `columns/0`, a malformed or empty `sorts/0`, or a built-in view
  whose definition the page does not allow.
  """
  @spec validate!() :: :ok
  def validate! do
    case Enum.filter(
           configured_pages() ++ CatalogContributions.entries("views.pages"),
           &(&1 in @upstream_pages)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream view pages are always present, remove #{inspect(dups)} " <>
                "from the configured pages"
    end

    CatalogContributions.validate!("views.pages", @upstream_pages ++ legacy_pages())

    permissions = PermissionCatalog.names()
    Enum.each(pages(), &validate_page!(&1, permissions))

    keys = Enum.map(pages(), & &1.key())

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate view page key #{inspect(dup)}"
    end
  end

  @required [key: 0, permission: 0, filters: 0, columns: 0, default_columns: 0, sorts: 0]

  defp validate_page!(page, permissions) do
    validate_module!(page)
    key = page.key()
    validate_key!(page, key)
    validate_permission!(page, key, permissions)
    validate_columns!(page, key)
    validate_sorts!(page, key)
    validate_text!(page, key)
    Enum.each(page.built_in_views(), &validate_built_in!(page, key, &1))
  end

  defp validate_text!(page, key) do
    taken = ~w(view edited cols sort) ++ Enum.map(page.filters(), &elem(&1, 0))

    valid? =
      is_boolean(page.save_text?()) and
        Enum.all?(page.text_params(), fn
          {name, {:text, max}} when is_binary(name) and is_integer(max) and max > 0 ->
            name not in taken

          _other ->
            false
        end)

    unless valid? do
      raise ArgumentError,
            "view page #{inspect(key)} needs text_params/0 of {name, {:text, max}} " <>
              "named apart from its filters"
    end
  end

  defp validate_module!(page) do
    exported? =
      is_atom(page) and match?({:module, _}, Code.ensure_loaded(page)) and
        Enum.all?([{:built_in_views, 0} | @required], fn {name, arity} ->
          function_exported?(page, name, arity)
        end)

    unless exported?, do: raise(ArgumentError, "#{inspect(page)} is not a GoodBase.Views.Page")
  end

  defp validate_key!(page, key) do
    unless is_binary(key) and Regex.match?(@key_format, key) do
      raise ArgumentError,
            "view page key #{inspect(key)} must use lowercase letters, digits, _ or :, " <>
              "starting with a letter (#{inspect(page)})"
    end
  end

  defp validate_permission!(page, key, permissions) do
    unless is_nil(page.permission()) or MapSet.member?(permissions, page.permission()) do
      raise ArgumentError,
            "view page #{inspect(key)} names unknown permission #{inspect(page.permission())}"
    end
  end

  defp validate_columns!(page, key) do
    columns = page.columns()

    for {name, list} <- [
          default_columns: page.default_columns(),
          required_columns: page.required_columns()
        ],
        not (is_list(list) and Enum.all?(list, &(&1 in columns))) do
      raise ArgumentError, "view page #{inspect(key)} has #{name} outside columns/0"
    end

    if page.default_columns() == [],
      do: raise(ArgumentError, "view page #{inspect(key)} has no default columns")
  end

  defp validate_sorts!(page, key) do
    sorts = page.sorts()

    unless is_list(sorts) and sorts != [] and Enum.all?(sorts, &sort?/1) do
      raise ArgumentError,
            "view page #{inspect(key)} needs sorts/0 of \"field.asc\" or \"field.desc\""
    end
  end

  defp sort?(sort), do: is_binary(sort) and Regex.match?(~r/\A[a-z0-9_.]+\.(asc|desc)\z/, sort)

  defp validate_built_in!(page, key, view) do
    changeset =
      Definition.cast(
        Changeset.change({%{}, %{filters: :map, columns: {:array, :string}, sort: :string}}),
        page,
        view,
        true
      )

    unless is_binary(view[:key]) and is_binary(view[:label]) and changeset.valid? do
      raise ArgumentError,
            "view page #{inspect(key)} has an invalid built-in view #{inspect(view[:key])}"
    end
  end
end
