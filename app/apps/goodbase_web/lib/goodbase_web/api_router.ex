defmodule GoodBaseWeb.ApiRouter do
  @moduledoc """
  How a user app adds routes to the JSON API under `/api/v1`.

  The user app writes its own router with `use GoodBaseWeb.ApiRouter` and
  names it in config:

      config :goodbase_web, :api_router, MyAppWeb.ApiRouter

      defmodule MyAppWeb.ApiRouter do
        use GoodBaseWeb.ApiRouter

        scope "/api/v1", MyAppWeb.Api do
          pipe_through :api_authenticated

          get "/widgets", WidgetController, :index
        end

        scope "/api/v1", MyAppWeb.Api do
          pipe_through :api_write

          post "/widgets", WidgetController, :create
        end
      end

  `GoodBaseWeb.Router` forwards every `/api/v1` request that none of its own
  routes takes to that router, after its `:api` pipeline (JSON, CORS and the
  OpenAPI spec) has run. The CORS preflight route already answers `OPTIONS`
  for every API path. `use GoodBaseWeb.ApiRouter` gives the router the same
  `:api_authenticated` and `:api_write` pipelines the upstream routes use.

  `GoodBaseWeb.ApiSpec` adds the router's `/api/v1` routes to the one spec,
  so they appear at `/api/v1/openapi` and in `just cli spec`. Paths are
  written in full, `/api/v1` included. The upstream router matches first, so a
  route with the same verb and path as an upstream one never runs and is left
  out of the spec, as are `OPTIONS` routes (the preflight answers those) and
  any route outside `/api/v1`.

  The router is looked up on each request, so the upstream app never depends
  on the user app at compile time.
  """
  @behaviour Plug

  @prefix ["api", "v1"]

  @doc """
  Turns the module into a router for API routes, with the `:api_authenticated`
  and `:api_write` pipelines.
  """
  defmacro __using__(_opts) do
    quote do
      use Phoenix.Router, helpers: false

      import Plug.Conn
      import Phoenix.Controller

      require GoodBaseWeb.ApiRouter

      GoodBaseWeb.ApiRouter.pipelines()
    end
  end

  @doc """
  Defines the API key pipelines. `:api_authenticated` needs an API key;
  `:api_write` needs a private (`sk_`) one. Upstream's router and every user
  API router define them here, so the two cannot drift apart.
  """
  defmacro pipelines do
    quote do
      pipeline :api_authenticated do
        plug GoodBaseWeb.Plugs.ApiAuth, :require_api_auth
      end

      pipeline :api_write do
        plug GoodBaseWeb.Plugs.ApiAuth, :require_api_auth
        plug GoodBaseWeb.Plugs.ApiAuth, :require_write_access
      end
    end
  end

  @doc """
  The user app's API router, from `config :goodbase_web, :api_router`, or nil.
  """
  @spec router() :: module() | nil
  def router, do: Application.get_env(:goodbase_web, :api_router)

  @doc """
  The user app's routes that the forward can reach, as
  `Phoenix.Router.__routes__/0` lists them: those under `/api/v1`, except
  `OPTIONS` routes, which the upstream preflight route answers.
  """
  @spec routes() :: [map()]
  def routes do
    case router() do
      nil -> []
      router -> Enum.filter(router.__routes__(), &reachable?/1)
    end
  end

  defp reachable?(%{verb: verb, path: path}),
    do: verb != :options and String.starts_with?(path, "/api/v1/")

  @impl Plug
  def init(opts), do: opts

  # `GoodBaseWeb.Router` forwards here from "/api/v1", which moves that prefix
  # into `script_name`. Put it back, so the user router matches full paths:
  # the same paths it declares and the spec lists.
  @impl Plug
  def call(conn, _opts) do
    {script_name, @prefix} = Enum.split(conn.script_name, -length(@prefix))
    conn = %{conn | script_name: script_name, path_info: @prefix ++ conn.path_info}

    case router() do
      nil -> raise Phoenix.Router.NoRouteError, conn: conn, router: GoodBaseWeb.Router
      router -> router.call(conn, router.init([]))
    end
  end
end
