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

  Pass `default_tools: true` (admin servers only) to mount
  `GoodBase.MCP.AdminTools.components/0` right after `AdminCore`, ahead of the
  listed `components:`. A module listed more than once is then mounted once.

  It uses `Arbor.MCP.Server.Handler` and `Arbor.MCP.Server.DSL`, passing
  `name`, `version`, `instructions` and `components` through, with
  `GoodBase.MCP.Tools.Core` (or `GoodBase.MCP.Tools.AdminCore` when
  `admin: true`) always first among the components. `init/1` starts with an
  empty state map and may be overridden. `tools/list` shows only the tools
  the request may call: its token holds the tool's scope and its caller
  holds the tool's permission (or superadmin access on an admin server).

  Declare tools in `GoodBase.MCP.Tools` component modules, not here: a tool
  declared in the server module has no `access` rule, and
  `GoodBase.MCP.Policy` rejects it. Each MCP Apps view needs its own `access`
  rule. Only compatible clients see the views they can read. Set `page_size`
  to page the selected tools and resources, sorted by name and URI respectively.
  If the selected list changes between pages, restart that list without a
  cursor after the server returns `-32602`.
  """

  alias Arbor.MCP.{Apps, Error}
  alias Arbor.MCP.Server.Context, as: RequestContext
  alias Arbor.MCP.Server.DSL.Builder
  alias GoodBase.MCP
  alias GoodBase.MCP.{AdminTools, Catalog, ClientCapabilities, Context, Middleware, Policy}

  @doc false
  defmacro __using__(opts) do
    {admin?, opts} = Keyword.pop(opts, :admin, false)

    unless is_boolean(admin?) do
      raise ArgumentError, "admin: must be a boolean, got: #{inspect(admin?)}"
    end

    audience = if admin?, do: :admin, else: :account
    core = if admin?, do: GoodBase.MCP.Tools.AdminCore, else: GoodBase.MCP.Tools.Core
    {default_tools?, opts} = Keyword.pop(opts, :default_tools, false)
    defaults = default_components(default_tools?, admin?)
    listed = expand_components(opts, __CALLER__)
    components = [core | defaults ++ listed]
    components = if default_tools?, do: Enum.uniq(components), else: components
    opts = Keyword.put(opts, :components, components)

    quote do
      use Arbor.MCP.Server.Handler
      use Arbor.MCP.Server.DSL, unquote(opts)
      @before_compile GoodBase.MCP.Server

      @doc "Starts the server with an empty state map. Overridable."
      @impl GenServer
      @spec init(term()) :: {:ok, map()}
      def init(_args), do: {:ok, %{}}

      defoverridable init: 1

      @doc "Pages tools after applying the caller's access rules and the client's UI support."
      @impl Arbor.MCP.Server.Handler
      def handle_list_tools(cursor, state) do
        MCP.Server.list_page(__MODULE__, :tools, cursor, state)
      end

      @doc "Returns the original schema for header checks, even for tools hidden from this client."
      @impl Arbor.MCP.Server.Handler
      def handle_get_tool(name, state) do
        tool =
          Enum.find_value(__mcp_dsl_component__().tools, fn entry ->
            if entry.id == name, do: entry.definition
          end)

        {:ok, tool, state}
      end

      @doc "The maximum number of visible tools or resources per page, or nil for all."
      @spec __goodbase_mcp_page_size__() :: pos_integer() | nil
      def __goodbase_mcp_page_size__, do: unquote(Keyword.get(opts, :page_size))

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

  @doc "Wraps Arbor's resource callbacks after its DSL generates them."
  defmacro __before_compile__(_env) do
    quote do
      defoverridable handle_list_resources: 2, handle_read_resource: 2

      @doc "Pages readable resources, leaving resource-free servers to Arbor's default handler."
      @impl Arbor.MCP.Server.Handler
      def handle_list_resources(cursor, state) do
        if Enum.empty?(__mcp_dsl_component__().resources),
          do: super(cursor, state),
          else: MCP.Server.list_page(__MODULE__, :resources, cursor, state)
      end

      @doc "Runs resource middleware for explicit reads, including reads from text clients."
      @impl Arbor.MCP.Server.Handler
      def handle_read_resource(uri, state) do
        MCP.Server.read_resource(uri, fn -> super(uri, state) end)
      end
    end
  end

  @doc "Passes the current host's Apps support to view middleware without gating explicit reads."
  @spec read_resource(String.t(), (-> tuple())) :: tuple()
  def read_resource(uri, read) do
    request =
      if Policy.ui_resource?(uri),
        do: %{kind: :resource, uri: uri, apps?: Apps.supported?(ClientCapabilities.current())},
        else: %{kind: :resource, uri: uri}

    Middleware.run(request, fn _ -> read.() end)
  end

  @doc "Unpaged definitions for a server and its mounted extra components."
  @spec catalog(module(), [module()]) :: map()
  def catalog(server, extras) do
    infos = Enum.map([server | extras], & &1.__mcp_dsl_component__())

    %{
      server: server,
      tools: for(info <- infos, tool <- info.tools, do: tool.definition),
      resources: for(info <- infos, resource <- info.resources, do: resource.definition)
    }
  end

  @doc "Selects the same unpaged definitions for discovery and listing in this protocol era."
  @spec select(map(), Policy.audience(), Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def select(catalog, audience, caller, capabilities) do
    rules = Policy.rules(audience)
    era = RequestContext.current().era
    Catalog.select(catalog.tools, catalog.resources, rules, caller, capabilities, era)
  end

  @doc "Selects the caller's catalog before paging direct or composed declarations."
  @spec list_page(module() | map(), :tools | :resources, term(), term()) :: tuple()
  def list_page(server, kind, cursor, state) when is_atom(server),
    do: list_page(catalog(server, []), kind, cursor, state)

  def list_page(%{server: server} = definitions, kind, cursor, state) do
    audience = server.__goodbase_mcp_audience__()
    page_size = server.__goodbase_mcp_page_size__()

    case select(definitions, audience, Context.current(), ClientCapabilities.current()) do
      {:ok, catalog} ->
        page(Map.fetch!(catalog, kind), kind, cursor, page_size, state)

      {:error, _reason} ->
        {:error, Error.protocol_error(-32_603, "Invalid MCP catalog"), state}
    end
  end

  defp page(items, _kind, cursor, nil, state), do: Builder.list_page(items, cursor, nil, state)

  defp page(items, kind, cursor, page_size, state) do
    # Arbor owns the offset. It is meaningful only for the ordered list that issued it.
    digest = :crypto.hash(:sha256, :erlang.term_to_binary({kind, items}, [:deterministic]))

    with {:ok, inner} <- unwrap_cursor(cursor, digest),
         {:ok, page, next, state} <- Builder.list_page(items, inner, page_size, state) do
      bound = if next, do: Base.url_encode64(digest <> next, padding: false)
      {:ok, page, bound, state}
    else
      :error -> {:error, Error.protocol_error(-32_602, "Invalid cursor"), state}
      error -> error
    end
  end

  defp unwrap_cursor(nil, _digest), do: {:ok, nil}

  defp unwrap_cursor(cursor, digest) when is_binary(cursor) do
    case Base.url_decode64(cursor, padding: false) do
      {:ok, <<^digest::binary-size(32), inner::binary>>} -> {:ok, inner}
      _invalid -> :error
    end
  end

  defp unwrap_cursor(_, _), do: :error

  defp default_components(false, _admin?), do: []

  defp default_components(true, true) do
    # The caller may compile in parallel with Core, so wait for the module
    # that the macro calls instead of assuming it is loaded.
    Code.ensure_compiled!(AdminTools)
    AdminTools.components()
  end

  defp default_components(true, false) do
    raise ArgumentError, "default_tools: true requires admin: true"
  end

  defp default_components(other, _admin?) do
    raise ArgumentError, "default_tools: must be a boolean, got: #{inspect(other)}"
  end

  defp expand_components(opts, env) do
    case Macro.expand(Keyword.get(opts, :components, []), env) do
      modules when is_list(modules) -> Enum.map(modules, &Macro.expand(&1, env))
      _other -> raise ArgumentError, "components: must be a compile-time list of modules"
    end
  end
end

defmodule GoodBase.MCP.Server.Annotations do
  @moduledoc false
  @behaviour Arbor.MCP.Server.Middleware

  alias Arbor.MCP.Apps
  alias GoodBase.MCP.{ClientCapabilities, Declarations}

  @impl true
  def call(%{method: "tools/list"} = request, next, compiled)
      when map_size(compiled.tool_meta) > 0 do
    decorate(next.(request), "tools", &Declarations.decorate_tool(&1, compiled))
  end

  def call(%{method: "resources/read", params: %{"uri" => uri}} = request, next, compiled)
      when is_map_key(compiled.resource_meta, uri) do
    decorate(next.(request), "contents", fn
      %{"uri" => ^uri} = item -> Declarations.decorate_content(item, compiled)
      item -> {:ok, item}
    end)
  end

  def call(request, next, _compiled), do: next.(request)

  defp decorate({:ok, result} = response, key, annotate) when is_map_key(result, key) do
    if Apps.supported?(ClientCapabilities.current()) do
      case annotate_items(result[key], annotate, []) do
        {:ok, items} -> {:ok, Map.put(result, key, items)}
        {:error, _} -> {:error, %{"code" => -32_603, "message" => "Conflicting MCP metadata"}}
      end
    else
      response
    end
  end

  defp decorate(response, _, _), do: response

  defp annotate_items([], _, acc), do: {:ok, Enum.reverse(acc)}

  defp annotate_items([item | rest], annotate, acc) do
    with {:ok, updated} <- annotate.(item) do
      annotate_items(rest, annotate, [updated | acc])
    end
  end
end
