defmodule GoodBase.MCP.Server do
  @moduledoc """
  An MCP server module: the handler the MCP endpoint serves.

      defmodule MyApp.MCP.Server do
        use GoodBase.MCP.Server,
          name: "my-app",
          version: "1.0.0",
          instructions: "...",
          components: [MyApp.MCP.InvoiceTools]
      end

      config :goodbase, GoodBase.MCP, server: MyApp.MCP.Server

  For the superadmin endpoint (`/admin/mcp`), pass `admin: true`:

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [GoodBase.MCP.AdminTools.DebugLog]
      end

      config :goodbase, GoodBase.MCP, admin_server: MyApp.MCP.AdminServer

  It uses `Arbor.MCP.Server.Handler` and `Arbor.MCP.Server.DSL`, passing
  `name`, `version`, `instructions` and `components` through, with
  `GoodBase.MCP.Tools.Core` (or `GoodBase.MCP.Tools.AdminCore` when
  `admin: true`) always first among the components. `init/1` starts with an
  empty state map and may be overridden. `tools/list` shows only the tools
  the request may call: its token holds the tool's scope and its caller
  holds the tool's permission (or superadmin access on an admin server).

  Declare tools in `GoodBase.MCP.Tools` component modules, not here: a tool
  declared in the server module has no `access` rule, and
  `GoodBase.MCP.Policy` rejects it. The only resources supported are MCP Apps
  views (`ui://` URIs with the `text/html;profile=mcp-app` MIME type), each
  with its own `access` rule; other resources, resource templates and prompts
  are refused.
  """

  @doc false
  defmacro __using__(opts) do
    {admin?, opts} = Keyword.pop(opts, :admin, false)

    unless is_boolean(admin?) do
      raise ArgumentError, "admin: must be a boolean, got: #{inspect(admin?)}"
    end

    audience = if admin?, do: :admin, else: :account
    core = if admin?, do: GoodBase.MCP.Tools.AdminCore, else: GoodBase.MCP.Tools.Core
    components = [core | expand_components(opts, __CALLER__)]
    opts = Keyword.put(opts, :components, components)

    quote do
      use Arbor.MCP.Server.Handler
      use Arbor.MCP.Server.DSL, unquote(opts)

      @doc "Starts the server with an empty state map. Overridable."
      @impl GenServer
      @spec init(term()) :: {:ok, map()}
      def init(_args), do: {:ok, %{}}

      defoverridable init: 1

      @doc "Lists only the tools the request may call (`GoodBase.MCP.Policy.callable?/3`)."
      @impl Arbor.MCP.Server.Handler
      def handle_list_tools(cursor, state) do
        alias GoodBase.MCP.{Context, Policy}

        with {:ok, tools, next_cursor, state} <- super(cursor, state) do
          rules = Policy.rules(unquote(audience))
          context = Context.current()
          tools = Enum.filter(tools, &Policy.callable?(rules, &1.name, context))
          {:ok, tools, next_cursor, state}
        end
      end

      @doc "Marks this module as a `GoodBase.MCP.Server`, for `GoodBase.MCP.Policy`."
      @spec __goodbase_mcp_server__() :: true
      def __goodbase_mcp_server__, do: true

      @doc "The endpoint audience (`:account` or `:admin`), for `GoodBase.MCP.Policy`."
      @spec __goodbase_mcp_audience__() :: :account | :admin
      def __goodbase_mcp_audience__, do: unquote(audience)

      @doc "The component modules, core tools first, for `GoodBase.MCP.Policy`."
      @spec __goodbase_mcp_components__() :: [module()]
      def __goodbase_mcp_components__, do: unquote(components)
    end
  end

  defp expand_components(opts, env) do
    case Macro.expand(Keyword.get(opts, :components, []), env) do
      modules when is_list(modules) -> Enum.map(modules, &Macro.expand(&1, env))
      _other -> raise ArgumentError, "components: must be a compile-time list of modules"
    end
  end
end
