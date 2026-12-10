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

  It uses `Arbor.MCP.Server.Handler` and `Arbor.MCP.Server.DSL`, passing
  `name`, `version`, `instructions` and `components` through, with
  `GoodBase.MCP.Tools.Core` always first among the components. `init/1`
  starts with an empty state map and may be overridden. `tools/list` shows
  only the tools the request may call: its token holds the tool's scope and
  its member the tool's permission.

  Declare tools in `GoodBase.MCP.Tools` component modules, not here: a tool
  declared in the server module has no `access` rule, and
  `GoodBase.MCP.Policy` rejects it. Resources, resource templates and prompts
  are not supported yet.
  """

  @doc false
  defmacro __using__(opts) do
    components = [GoodBase.MCP.Tools.Core | expand_components(opts, __CALLER__)]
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
          rules = Policy.rules()
          context = Context.current()
          tools = Enum.filter(tools, &Policy.callable?(rules, &1.name, context))
          {:ok, tools, next_cursor, state}
        end
      end

      @doc "Marks this module as a `GoodBase.MCP.Server`, for `GoodBase.MCP.Policy`."
      @spec __goodbase_mcp_server__() :: true
      def __goodbase_mcp_server__, do: true

      @doc "The component modules, `GoodBase.MCP.Tools.Core` first, for `GoodBase.MCP.Policy`."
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
