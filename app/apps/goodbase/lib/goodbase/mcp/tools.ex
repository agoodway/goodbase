defmodule GoodBase.MCP.Tools do
  @moduledoc """
  A module of MCP tools, used as a component of a `GoodBase.MCP.Server`.

      defmodule MyApp.MCP.InvoiceTools do
        use GoodBase.MCP.Tools

        access "list_invoices", scope: :read, permission: "invoices:view"
        tool "list_invoices", "List the account's invoices" do
          run fn _args, state -> ... end
        end
      end

  It uses `Arbor.MCP.Server.Handler` and `Arbor.MCP.Server.DSL`, so `tool`,
  `param`, `run` and the rest of the DSL are available, and adds `access/2`.
  Every tool needs exactly one `access` rule; `GoodBase.MCP.Policy` checks
  that when the MCP server starts.

  A module may also declare MCP Apps views, `ui://` HTML resources a host
  renders for a tool. Each needs an `access` rule keyed by its URI, checked on
  every `resources/read`:

      access "show_invoice", scope: :read, permission: "invoices:view"
      tool "show_invoice", "Show an invoice" do
        meta %{"ui" => %{"resourceUri" => "ui://invoices/card.html"}}
        run fn args, state -> {:ok, GoodBase.MCP.Result.ok(invoice, %{"id" => id}), state} end
      end

      access "ui://invoices/card.html", scope: :read, permission: "invoices:view"
      resource "ui://invoices/card.html", "Invoice card" do
        mime_type "text/html;profile=mcp-app"
        read fn %{uri: uri}, state -> {:ok, GoodBase.MCP.Result.view(uri, html), state} end
      end
  """

  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.PluginTool

  @doc false
  defmacro __using__(_opts) do
    quote do
      use Arbor.MCP.Server.Handler
      use Arbor.MCP.Server.DSL

      import GoodBase.MCP.Tools, only: [access: 2, plugin_tool: 3]

      Module.register_attribute(__MODULE__, :goodbase_mcp_plugins, accumulate: true)
      Module.register_attribute(__MODULE__, :goodbase_mcp_access, accumulate: true)
      Module.register_attribute(__MODULE__, :goodbase_mcp_access_options, accumulate: true)
      Module.register_attribute(__MODULE__, :goodbase_mcp_kinds, accumulate: true)
      @before_compile GoodBase.MCP.Tools

      @doc "The `access` rules declared in this module, as `{tool, scope, permission, superadmin?}`."
      @spec __mcp_access__() :: [{String.t(), :read | :write, String.t() | nil, boolean()}]
      def __mcp_access__, do: __goodbase_mcp_access__()

      @doc "Rule options beyond `__mcp_access__/0`, by MCP entry name, as `service_account:`."
      @spec __mcp_access_options__() :: %{String.t() => keyword()}
      def __mcp_access_options__, do: __goodbase_mcp_access_options__()

      @doc "Static plugin contracts indexed by tool name."
      @spec __mcp_plugin_tools__() :: map()
      def __mcp_plugin_tools__, do: __goodbase_mcp_plugins__()

      @doc "Declared access kinds indexed by MCP entry name."
      @spec __mcp_access_kinds__() :: map()
      def __mcp_access_kinds__, do: __goodbase_mcp_kinds__()
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    plugins = env.module |> Module.get_attribute(:goodbase_mcp_plugins) |> Map.new()
    kinds = env.module |> Module.get_attribute(:goodbase_mcp_kinds) |> Map.new()
    options = env.module |> Module.get_attribute(:goodbase_mcp_access_options) |> Map.new()
    rules = env.module |> Module.get_attribute(:goodbase_mcp_access) |> Enum.reverse()

    case rules -- Enum.uniq_by(rules, &elem(&1, 0)) do
      [] ->
        :ok

      [{tool, _scope, _permission, _superadmin?} | _] ->
        raise ArgumentError, "access #{inspect(tool)} is declared more than once"
    end

    # Private, and called from __mcp_access__/0: the rules are only known
    # here, at the end of the module body.
    quote do
      defp __goodbase_mcp_plugins__, do: unquote(Macro.escape(plugins))

      defp __goodbase_mcp_kinds__, do: unquote(Macro.escape(kinds))
      defp __goodbase_mcp_access__, do: unquote(Macro.escape(rules))
      defp __goodbase_mcp_access_options__, do: unquote(Macro.escape(options))
    end
  end

  @doc """
  Declares who may call the tool named `tool`.

  - `scope:` is required: `:read` needs the `mcp:read` OAuth scope, `:write`
    needs `mcp:write`. Write does not imply read.
  - Either `permission:` (a permission name from the `GoodBase.Authorization`
    catalog, or `nil` for any member who may connect) or `superadmin: true`
    (for tools on an admin MCP server) is required, never both.
  - `service_account:` is optional. A service account may call a tool whose
    permission it holds, unless the tool says `service_account: false`. With
    `permission: nil` it may not, unless the tool says `service_account: true`.
    A tool that accepts one must not expect `scope.user`.

  Raises `ArgumentError` at compile time when an option is missing or invalid.
  The rule is not sent to clients.
  """
  defmacro access(tool, opts) do
    {kind, opts} =
      if Keyword.keyword?(opts), do: Keyword.pop(opts, :kind, :tool), else: {:tool, opts}

    unless kind in [:tool, :prompt, :resource, :resource_template],
      do: raise(ArgumentError, "invalid access kind")

    {rule, options} = validate!(tool, opts)

    quote do
      @goodbase_mcp_kinds {unquote(tool), unquote(kind)}
      @goodbase_mcp_access unquote(Macro.escape(rule))
      if unquote(options != []) do
        @goodbase_mcp_access_options {unquote(tool), unquote(options)}
      end
    end
  end

  @doc """
  Declares a static account plugin tool with closed input and output fields.
  The host checks the declaration against the installed operation at startup.

      access "loyalty_balance", scope: :read, permission: "plugin:acme.loyalty:view"
      plugin_tool "loyalty_balance", "View points",
        plugin: "acme.loyalty", operation: "balance", version: 1,
        kind: :read, input: %{}, output: %{"points" => "integer"}
  """
  defmacro plugin_tool(name, description, opts) when is_binary(name) do
    unless Macro.quoted_literal?(opts) and Keyword.keyword?(opts),
      do: raise(ArgumentError, "plugin_tool requires literal options")

    contract =
      Map.new(opts, fn
        {key, {:%{}, _, fields}} -> {key, Map.new(fields)}
        pair -> pair
      end)

    {input, output} = PluginTool.schemas(contract)
    contract = Macro.escape(contract)

    quote do
      @goodbase_mcp_plugins {unquote(name), unquote(contract)}
      tool unquote(name), unquote(description) do
        input_schema(unquote(Macro.escape(input)))
        output_schema(unquote(Macro.escape(output)))

        run(fn args, state ->
          PluginTool.run(unquote(name), unquote(contract), args, state)
        end)
      end
    end
  end

  defp validate!(tool, opts) do
    unless is_binary(tool) and Keyword.keyword?(opts) do
      raise ArgumentError,
            "access/2 expects a literal tool name and options, as in " <>
              ~s|access "list_things", scope: :read, permission: "things:view"|
    end

    {scope, permission, rule_opts} = Rule.validate_options!("access #{inspect(tool)}", opts)

    if Keyword.get(rule_opts, :superadmin_login, false),
      do:
        raise(ArgumentError, "access #{inspect(tool)}: superadmin_login: true is for API actions")

    if match?("plugin:" <> _, permission) and Keyword.get(rule_opts, :cross_account, false),
      do: raise(ArgumentError, "plugin tools cannot declare cross_account access")

    rule = {tool, scope, permission, Keyword.get(rule_opts, :superadmin, false)}
    {rule, Keyword.take(rule_opts, [:service_account])}
  end
end
