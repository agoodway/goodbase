defmodule GoodBase.Views.Page do
  @moduledoc """
  A page type that supports saved views (`GoodBase.Views`), such as the
  account members list (`GoodBase.Views.Pages.Members`, key `members`).
  Page types are code, listed under
  `config :goodbase, GoodBase.Views, pages: [...]` after the upstream ones
  (`GoodBase.Views.Catalog`), so adopting views on a list needs no schema
  change.

  `use GoodBase.Views.Page` and define the required callbacks:

    * `key/0` - the page key stored on its views (`^[a-z][a-z0-9_:]{0,62}$`)
    * `permission/0` - the catalog permission needed to open the page, and
      so to list, open or save its views
    * `filters/0` - the view-savable filter parameters and their value
      types (`GoodBase.Views.Param`): the same allowlist the page reads
      from its URL
    * `columns/0` and `default_columns/0` - the column catalog's keys, and
      those a new view shows
    * `sorts/0` - the orders a view may hold, as `field.asc` or
      `field.desc`; the first is the default

  The optional callbacks have defaults and may be overridden:

    * `text_params/0` - free-text parameters the page's own search input
      owns, apart from LiveFilter, such as `[{"q", {:text, 500}}]` (none).
      The URL keeps them across filter, column and order changes; resetting
      or switching views drops them.
    * `save_text?/0` - whether saved views store the text parameters too
      (false: they stay in the current URL only)
    * `pagination_params/0` - parameters that name a page or a cursor,
      dropped by every change to the list's state
      (`page`, `cursor`, `after` and `before`)
    * `required_columns/0` - columns every view shows, first (none)
    * `built_in_views/0` - the page's fixed views, never stored (one "All"
      view of the default columns and order)
    * `validate_refs/2` - checks that the records filters name belong to
      the scope's account (`:ok`)
    * `resolve/2` - splits a stored definition into what still applies and
      what no longer does (`GoodBase.Views.Definition.tolerate/2`); a page
      whose filters name records also drops the ones that are gone

  ## Example

      defmodule MyApp.Views.Pages.Orders do
        use GoodBase.Views.Page

        def key, do: "orders"
        def permission, do: "orders:view"
        def filters, do: [{"status", {:pattern, ~r/\\Aeq\\.(open|paid)\\z/}}]
        def columns, do: ~w(number customer total status placed)
        def default_columns, do: ~w(number customer total status)
        def sorts, do: ~w(placed.desc placed.asc total.desc)
      end
  """

  alias GoodBase.Accounts.Scope

  @typedoc "A view's definition: its filters, ordered columns and order."
  @type definition :: %{
          filters: %{String.t() => String.t()},
          columns: [String.t()],
          sort: String.t()
        }

  @typedoc """
  What `resolve/2` left out of a definition: the filter parameters and
  columns dropped, and whether the order or the columns were repaired.
  """
  @type dropped :: %{filters: [String.t()], columns: [String.t()], repaired: [atom()]}

  @typedoc "A fixed view a page declares in code."
  @type built_in :: %{
          key: String.t(),
          label: String.t(),
          filters: %{String.t() => String.t()},
          columns: [String.t()],
          sort: String.t()
        }

  @callback key() :: String.t()
  @callback permission() :: String.t() | nil
  @callback filters() :: GoodBase.Views.Param.allow()
  @callback columns() :: [String.t()]
  @callback default_columns() :: [String.t()]
  @callback sorts() :: [String.t()]
  @callback text_params() :: GoodBase.Views.Param.allow()
  @callback save_text?() :: boolean()
  @callback pagination_params() :: [String.t()]
  @callback required_columns() :: [String.t()]
  @callback built_in_views() :: [built_in()]
  @callback validate_refs(Scope.t(), %{String.t() => String.t()}) ::
              :ok | {:error, %{String.t() => [String.t()]}}
  @callback resolve(Scope.t(), definition()) :: {definition(), dropped()}

  defmacro __using__(_opts) do
    definition = GoodBase.Views.Definition

    quote do
      @behaviour GoodBase.Views.Page

      @impl GoodBase.Views.Page
      @spec text_params() :: GoodBase.Views.Param.allow()
      def text_params, do: []

      @impl GoodBase.Views.Page
      @spec save_text?() :: boolean()
      def save_text?, do: false

      @impl GoodBase.Views.Page
      @spec pagination_params() :: [String.t()]
      def pagination_params, do: ~w(page cursor after before)

      @impl GoodBase.Views.Page
      @spec required_columns() :: [String.t()]
      def required_columns, do: []

      @impl GoodBase.Views.Page
      @spec built_in_views() :: [GoodBase.Views.Page.built_in()]
      def built_in_views do
        [
          %{
            key: "all",
            label: "All",
            filters: %{},
            columns: default_columns(),
            sort: hd(sorts())
          }
        ]
      end

      @impl GoodBase.Views.Page
      @spec validate_refs(GoodBase.Accounts.Scope.t(), map()) :: :ok
      def validate_refs(_scope, _filters), do: :ok

      @impl GoodBase.Views.Page
      @spec resolve(GoodBase.Accounts.Scope.t(), GoodBase.Views.Page.definition()) ::
              {GoodBase.Views.Page.definition(), GoodBase.Views.Page.dropped()}
      def resolve(_scope, definition),
        do: unquote(definition).tolerate(__MODULE__, definition)

      defoverridable text_params: 0,
                     save_text?: 0,
                     pagination_params: 0,
                     required_columns: 0,
                     built_in_views: 0,
                     validate_refs: 2,
                     resolve: 2
    end
  end

  @doc "Filters of `page`, followed by its text parameters when `save_text?/0` is true."
  @spec saved_params(module()) :: GoodBase.Views.Param.allow()
  def saved_params(page),
    do: page.filters() ++ if(page.save_text?(), do: page.text_params(), else: [])
end
