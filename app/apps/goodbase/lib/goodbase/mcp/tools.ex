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
  """

  @scopes [:read, :write]

  @doc false
  defmacro __using__(_opts) do
    quote do
      use Arbor.MCP.Server.Handler
      use Arbor.MCP.Server.DSL

      import GoodBase.MCP.Tools, only: [access: 2]

      Module.register_attribute(__MODULE__, :goodbase_mcp_access, accumulate: true)
      @before_compile GoodBase.MCP.Tools

      @doc "The `access` rules declared in this module, as `{tool, scope, permission}`."
      @spec __mcp_access__() :: [{String.t(), :read | :write, String.t() | nil}]
      def __mcp_access__, do: __goodbase_mcp_access__()
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    rules = env.module |> Module.get_attribute(:goodbase_mcp_access) |> Enum.reverse()

    case rules -- Enum.uniq_by(rules, &elem(&1, 0)) do
      [] ->
        :ok

      [{tool, _scope, _permission} | _] ->
        raise ArgumentError, "access #{inspect(tool)} is declared more than once"
    end

    # Private, and called from __mcp_access__/0: the rules are only known
    # here, at the end of the module body.
    quote do
      defp __goodbase_mcp_access__, do: unquote(Macro.escape(rules))
    end
  end

  @doc """
  Declares who may call the tool named `tool`.

  - `scope:` is required: `:read` needs the `mcp:read` OAuth scope, `:write`
    needs `mcp:write`. Write does not imply read.
  - `permission:` is required: a permission name from the
    `GoodBase.Authorization` catalog, or `nil` for any member who may connect.

  Raises `ArgumentError` at compile time when either is missing or invalid.
  The rule is not sent to clients.
  """
  defmacro access(tool, opts) do
    rule = validate!(tool, opts)

    quote do
      @goodbase_mcp_access unquote(Macro.escape(rule))
    end
  end

  defp validate!(tool, opts) do
    unless is_binary(tool) and Keyword.keyword?(opts) do
      raise ArgumentError,
            "access/2 expects a literal tool name and options, as in " <>
              ~s|access "list_things", scope: :read, permission: "things:view"|
    end

    {tool, fetch_scope!(tool, opts), fetch_permission!(tool, opts)}
  end

  defp fetch_scope!(tool, opts) do
    case Keyword.fetch(opts, :scope) do
      {:ok, scope} when scope in @scopes ->
        scope

      {:ok, other} ->
        raise ArgumentError,
              "access #{inspect(tool)}: scope: must be :read or :write, got: #{Macro.to_string(other)}"

      :error ->
        raise ArgumentError, "access #{inspect(tool)}: scope: is required (:read or :write)"
    end
  end

  defp fetch_permission!(tool, opts) do
    case Keyword.fetch(opts, :permission) do
      {:ok, permission} when is_binary(permission) or is_nil(permission) ->
        permission

      {:ok, other} ->
        raise ArgumentError,
              "access #{inspect(tool)}: permission: must be a literal permission name or nil, " <>
                "got: #{Macro.to_string(other)}"

      :error ->
        raise ArgumentError,
              "access #{inspect(tool)}: permission: is required; " <>
                "write permission: nil to allow any member who may connect"
    end
  end
end
