defmodule GoodBaseWeb.ApiAccess do
  @moduledoc """
  Who may call each JSON API action: the same rule an MCP tool declares.

      defmodule MyAppWeb.Api.InvoiceController do
        use GoodBaseWeb, :controller
        use GoodBaseWeb.ApiAccess

        access :index, scope: :read, permission: "invoices:view"
        access :create, scope: :write, permission: "invoices:create"
        ...
      end

  - `scope:` is required: `:read` needs a key with `api:read`, `:write` needs
    `api:write`. Write does not imply read.
  - `permission:` is required: a permission name from the
    `GoodBase.Authorization` catalog, or `nil` for any member who may use the
    API (`api_keys:use`).

  `use GoodBaseWeb.ApiAccess` adds this module as a plug to the controller,
  after the plugs above it. It runs after `GoodBaseWeb.Plugs.ApiAuth` has
  authenticated the key, and answers 403 when the key lacks the scope or the
  member lacks the permission, with the same body the API's other 403s have.
  A missing scope also gets a `WWW-Authenticate` header naming it, as an MCP
  request does. On success it assigns `:api_access_rule`.

  `validate_routes/1` checks, when `:goodbase_web` starts, that every API
  route that takes a key has a rule and that every permission named is in the
  catalog, as `GoodBase.MCP.Policy` checks MCP tools when the server starts.
  An action without a rule raises at request time too, so it cannot run
  unchecked.
  """
  @behaviour Plug

  import Plug.Conn
  import Phoenix.Controller, only: [put_view: 2, render: 2]

  alias GoodBase.Authorization.Rule

  @channel "api"

  @doc false
  defmacro __using__(_opts) do
    quote do
      import GoodBaseWeb.ApiAccess, only: [access: 2]

      Module.register_attribute(__MODULE__, :goodbase_api_access, accumulate: true)
      @before_compile GoodBaseWeb.ApiAccess

      plug GoodBaseWeb.ApiAccess
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    rules = env.module |> Module.get_attribute(:goodbase_api_access) |> Enum.reverse()

    case rules -- Enum.uniq_by(rules, &elem(&1, 0)) do
      [] ->
        :ok

      [dup | _] ->
        raise ArgumentError, "access #{inspect(elem(dup, 0))} is declared more than once"
    end

    quote do
      @doc false
      def __api_access__, do: unquote(Macro.escape(rules))
    end
  end

  @doc """
  Declares who may call `action`, an action of this controller. See the
  module doc. Raises `ArgumentError` at compile time when an option is
  missing or invalid.
  """
  defmacro access(action, opts) do
    unless is_atom(action) do
      raise ArgumentError,
            "access/2 expects an action name and options, as in " <>
              ~s|access :index, scope: :read, permission: "things:view"|
    end

    {scope, permission, rule_opts} = Rule.validate_options!("access #{inspect(action)}", opts)

    quote do
      @goodbase_api_access unquote(Macro.escape({action, scope, permission, rule_opts}))
    end
  end

  @doc """
  The rules `controller` declares, by action, or `nil` for a controller that
  does not use this module.
  """
  @spec rules(module()) :: %{atom() => Rule.t()} | nil
  def rules(controller) do
    if Code.ensure_loaded?(controller) and function_exported?(controller, :__api_access__, 0) do
      Map.new(controller.__api_access__(), fn
        {action, scope, permission, opts} ->
          {action, Rule.new(@channel, scope, permission, opts)}

        {action, scope, permission} ->
          {action, Rule.new(@channel, scope, permission)}
      end)
    end
  end

  @doc "The rule for `action` of `controller`, or `nil`."
  @spec rule(module(), atom()) :: Rule.t() | nil
  def rule(controller, action), do: controller |> rules() |> Kernel.||(%{}) |> Map.get(action)

  ## Checking routes

  # Upstream's open API routes: the spec, its viewer, the CORS preflight and
  # the forward to the user app's router. Every other API route takes a key.
  @open_plugs [
    OpenApiSpex.Plug.RenderSpec,
    OpenApiSpex.Plug.SwaggerUI,
    GoodBaseWeb.ApiCors,
    GoodBaseWeb.ApiRouter
  ]

  @doc """
  The API routes that take a key: upstream's under `/api/v1` other than the
  spec, its viewer and the CORS preflight, then every reachable route of the
  user app's router (see `GoodBaseWeb.ApiRouter`).
  """
  @spec keyed_routes() :: [map()]
  def keyed_routes do
    upstream =
      Enum.filter(GoodBaseWeb.Router.__routes__(), fn route ->
        String.starts_with?(route.path, "/api/v1/") and route.plug not in @open_plugs
      end)

    upstream ++ GoodBaseWeb.ApiRouter.routes()
  end

  @doc """
  Checks `routes` (by default `keyed_routes/0`). Every route must reach a
  controller that uses this module and declares a rule for its action,
  naming a permission in the catalog.

  Which pipeline a route goes through is not recorded once the router is
  compiled, so it is not checked here. A route that skips
  `:api_authenticated` still fails safe: this plug answers 401 when no key
  was authenticated.

  Returns `:ok` or an error naming the first problem. Never raises.
  """
  @spec validate_routes([map()]) :: :ok | {:error, String.t()}
  def validate_routes(routes \\ keyed_routes()) do
    Enum.find_value(routes, :ok, fn route ->
      case check_route(route) do
        :ok -> nil
        {:error, _message} = error -> error
      end
    end)
  end

  @doc "`validate_routes/1`, raising `ArgumentError` on a problem."
  @spec validate_routes!([map()]) :: :ok
  def validate_routes!(routes \\ keyed_routes()) do
    case validate_routes(routes) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp check_route(%{plug: controller, plug_opts: action} = route) do
    where = "#{route.verb |> to_string() |> String.upcase()} #{route.path}"

    with :ok <- check_uses_access(controller, where),
         {:ok, rule} <- fetch_rule(controller, action, where) do
      check_permission(controller, action, rule)
    end
  end

  defp check_uses_access(controller, where) do
    if rules(controller),
      do: :ok,
      else:
        {:error,
         "#{where} goes to #{inspect(controller)}, which does not `use GoodBaseWeb.ApiAccess`"}
  end

  defp fetch_rule(controller, action, where) do
    case rule(controller, action) do
      nil ->
        {:error,
         "#{where} goes to #{inspect(controller)}.#{action}, which has no access rule; " <>
           "add access #{inspect(action)}, scope: ..., permission: ..."}

      rule ->
        {:ok, rule}
    end
  end

  defp check_permission(controller, action, rule) do
    if Rule.unknown_permission?(rule),
      do:
        {:error,
         "#{inspect(controller)}.#{action} needs permission #{inspect(rule.permission)}, " <>
           "which is not in the GoodBase.Authorization catalog"},
      else: :ok
  end

  ## Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    controller = Phoenix.Controller.controller_module(conn)
    action = Phoenix.Controller.action_name(conn)

    rule =
      rule(controller, action) ||
        raise ArgumentError,
              "#{inspect(controller)}.#{action} has no access rule; " <>
                "add access #{inspect(action)}, scope: ..., permission: ..."

    case conn.assigns do
      %{current_api_key: %{scopes: scopes}, current_scope: scope} ->
        cond do
          not Rule.scope_granted?(rule, scopes) -> insufficient_scope(conn, rule.scope)
          not Rule.permitted?(rule, scope) -> error(conn, :forbidden, :"403")
          true -> assign(conn, :api_access_rule, rule)
        end

      _unauthenticated ->
        error(conn, :unauthorized, :"401")
    end
  end

  # RFC 6750: the token is valid but lacks the scope the request needs.
  defp insufficient_scope(conn, scope) do
    conn
    |> put_resp_header(
      "www-authenticate",
      ~s|Bearer error="insufficient_scope", scope="#{scope}"|
    )
    |> error(:forbidden, :"403")
  end

  defp error(conn, status, template) do
    conn
    |> put_status(status)
    |> put_view(json: GoodBaseWeb.ErrorJSON)
    |> render(template)
    |> halt()
  end
end
