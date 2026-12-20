defmodule GoodBaseWeb.BrowserRouter do
  @moduledoc """
  How a user app adds browser pages under `/dashboard` and `/admin`.

  The user app writes its own router with `use GoodBaseWeb.BrowserRouter` and
  names it in config:

      config :goodbase_web, :browser_router, MyAppWeb.Router

      defmodule MyAppWeb.Router do
        use GoodBaseWeb.BrowserRouter

        account_scope MyAppWeb do
          live "/widgets", WidgetsLive, :index
        end

        admin_scope MyAppWeb.Admin do
          live "/billing", BillingLive, :index
        end
      end

  `account_scope/2` puts its routes under `/dashboard/accounts/:account_slug`
  in the dashboard layout, with `@current_account` loaded for a member, as
  upstream's account pages are. `admin_scope/2` puts them under `/admin`,
  for superadmins only; its pages render `Layouts.admin` themselves. Each
  defines a `live_session`, so call each once per router. Upstream's router
  uses the same macros, so the two cannot drift apart.

  `GoodBaseWeb.Router` sends every `/dashboard` and `/admin` request that none
  of its own routes takes to that router, so the upstream route wins a clash
  of verb and path. A route under any other path is never reached. Forwarding
  only those two prefixes keeps `~p` checking every other path at compile
  time; paths under them always pass the check. The router is looked up on
  each request, so the upstream app never depends on the user app at compile
  time.

  Navigating between an upstream page and a user page loads the page in full,
  since they belong to different routers; within the user router, LiveView
  navigation works as usual. The dashboard sidebar and admin nav link with
  full page loads anyway: add items to them with `config :goodbase_web,
  :dashboard_nav` and `:admin_nav`.
  """
  @behaviour Plug

  @doc """
  Turns the module into a router with upstream's browser pipelines and
  authentication plugs, and the `account_scope/2` and `admin_scope/2` macros.
  """
  defmacro __using__(_opts) do
    quote do
      use Phoenix.Router, helpers: false

      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
      import GoodBaseWeb.UserAuth

      import GoodBaseWeb.BrowserRouter,
        only: [
          account_scope: 2,
          account_scope: 3,
          admin_scope: 2,
          public_scope: 2,
          authenticated_user_scope: 2
        ]

      GoodBaseWeb.BrowserRouter.pipelines()
    end
  end

  @doc """
  Defines `:browser` (session, CSRF and the current scope), `:load_account`
  and `:without_root_menu`.
  """
  defmacro pipelines do
    quote do
      pipeline :browser do
        plug :accepts, ["html"]
        plug :fetch_session
        plug :fetch_live_flash
        plug :put_root_layout, html: {GoodBaseWeb.Layouts, :root}
        plug :protect_from_forgery
        plug :put_secure_browser_headers
        plug :fetch_current_scope_for_user
        plug GoodBaseWeb.Plugs.BrowserPlugs
      end

      pipeline :load_account do
        plug GoodBaseWeb.Plugs.LoadAccount
        plug GoodBaseWeb.PluginMount
      end

      # Pages whose layout has its own navigation leave the site-wide menu
      # out of the root layout.
      pipeline :without_root_menu do
        plug GoodBaseWeb.Plugs.HideRootMenu
      end
    end
  end

  @doc "Top-level browser routes registered under :public_browser_router."
  defmacro public_scope(alias, do: block) do
    quote do
      scope "/", unquote(alias) do
        pipe_through :browser

        live_session :public_user_app,
          on_mount: [
            {GoodBaseWeb.UserAuth, :mount_current_scope},
            {GoodBaseWeb.PluginMount, :public_router},
            {GoodBaseWeb.ConfiguredOnMount, :public_on_mount}
          ] do
          unquote(block)
        end
      end
    end
  end

  @doc "Top-level browser routes for signed-in users."
  defmacro authenticated_user_scope(alias, do: block) do
    quote do
      scope "/", unquote(alias) do
        pipe_through [:browser, :require_authenticated_user]

        live_session :authenticated_user_app,
          on_mount: [
            {GoodBaseWeb.UserAuth, :require_authenticated},
            {GoodBaseWeb.PluginMount, :public_router},
            {GoodBaseWeb.ConfiguredOnMount, :user_on_mount}
          ] do
          unquote(block)
        end
      end
    end
  end

  @doc """
  Routes under `/dashboard/accounts/:account_slug` for the account's members,
  in the dashboard layout. A LiveView gets `@current_scope` and
  `@current_account`; set `active_nav` to the key of its sidebar item. The
  hooks in `config :goodbase_web, :account_on_mount` run on mount after the
  account is loaded (see `GoodBaseWeb.AccountOnMount`).
  """
  defmacro account_scope(alias, opts \\ [], do: block) do
    choice = Keyword.validate!(opts, [:layout])[:layout]

    unless is_atom(choice) and not is_boolean(choice),
      do: raise(ArgumentError, "expected a dashboard layout atom")

    key = if choice, do: :goodbase_named_scope_index, else: :goodbase_account_scope_index
    index = Module.get_attribute(__CALLER__.module, key, 0)
    Module.put_attribute(__CALLER__.module, key, index + 1)

    name =
      cond do
        choice -> :"account_layout_#{index}"
        index == 0 -> :account_scoped
        true -> :"account_scoped_#{index}"
      end

    quote do
      scope "/dashboard/accounts/:account_slug", unquote(alias) do
        pipe_through [:browser, :require_authenticated_user, :load_account, :without_root_menu]

        live_session unquote(name),
          on_mount: [
            {GoodBaseWeb.UserAuth, :require_authenticated},
            {GoodBaseWeb.UserAuth, :load_account_context},
            GoodBaseWeb.PluginMount,
            {GoodBaseWeb.Dashboard, unquote(choice)},
            GoodBaseWeb.AccountOnMount,
            GoodBaseWeb.PluginEndpoint
          ],
          layout: {GoodBaseWeb.Layouts, :dashboard} do
          unquote(block)
        end
      end
    end
  end

  @doc """
  Routes under `/admin` for superadmins. A signed-out user is sent to log in;
  a signed-in user who is not a superadmin gets a 404, so the routes do not
  reveal that they exist.
  """
  defmacro admin_scope(alias, do: block) do
    quote do
      scope "/admin", unquote(alias) do
        pipe_through [
          :browser,
          :require_authenticated_user,
          :require_superadmin,
          :without_root_menu
        ]

        live_session :admin,
          on_mount: [
            {GoodBaseWeb.UserAuth, :require_authenticated},
            {GoodBaseWeb.UserAuth, :require_superadmin},
            {GoodBaseWeb.PluginMount, :admin_router},
            {GoodBaseWeb.ConfiguredOnMount, :admin_on_mount}
          ] do
          unquote(block)
        end
      end
    end
  end

  @doc """
  The configured browser routers, from `config :goodbase_web, :browser_router`.

  Accepts a single router module or a keyword list of `key: Module` (where
  `key: false` removes an entry), returning the loaded router modules in order.
  """
  @spec routers() :: [module()]
  def routers do
    case Application.get_env(:goodbase_web, :browser_router) do
      module when is_atom(module) ->
        if valid_router_module?(module), do: [module], else: []

      entries when is_list(entries) ->
        entries
        |> Enum.map(fn
          {key, module} when is_atom(key) -> module
          _ -> nil
        end)
        |> Enum.filter(&valid_router_module?/1)

      _other ->
        []
    end
  end

  defp valid_router_module?(module) when is_atom(module) and module not in [nil, false, true] do
    Code.ensure_loaded?(module) and function_exported?(module, :__routes__, 0)
  end

  defp valid_router_module?(_), do: false

  @doc "The first configured browser router from `config :goodbase_web, :browser_router`, or nil."
  @spec router() :: module() | nil
  def router, do: List.first(routers())

  @doc """
  Additional browser routers from `config :goodbase_web, :extra_browser_routers`,
  a keyword list of `key: RouterModule` (`key: false` removes an entry).

  Used by optional upstream apps so they can mount `/admin` or `/dashboard`
  routes without taking the user app's `:browser_router` slot.
  """
  @spec extra_routers() :: [module()]
  def extra_routers do
    case Application.get_env(:goodbase_web, :extra_browser_routers, []) do
      entries when is_list(entries) ->
        for {key, mod} when is_atom(key) and is_atom(mod) and not is_boolean(mod) <- entries,
            valid_router_module?(mod),
            do: mod

      _other ->
        []
    end
  end

  @impl Plug
  def init(opts), do: opts

  # `GoodBaseWeb.Router` reaches this through `match` with a wildcard, not
  # `forward`, so nothing moves into `script_name` and each router sees the
  # full path. The user router is tried first, then extra routers in config order.
  @impl Plug
  def call(conn, _opts) do
    case Enum.find(all_routers(), &GoodBaseWeb.RouterRegistry.match?(&1, conn)) do
      nil -> raise Phoenix.Router.NoRouteError, conn: conn, router: GoodBaseWeb.Router
      matched -> matched.call(conn, matched.init([]))
    end
  end

  @doc "Host routers precede admitted account and active administrative routers."
  def all_routers do
    plugins =
      for kind <- [:browser_router, :admin_router],
          row <- GoodBaseWeb.RouterRegistry.registrations(kind),
          kind == :browser_router or not is_nil(GoodBaseWeb.RouterRegistry.installation(row)),
          do: row.options.module

    routers() ++ extra_routers() ++ plugins
  end
end
