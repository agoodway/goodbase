defmodule GoodBase.WebMCP.Registry do
  @moduledoc "Builds a complete browser catalog before applying page and account restrictions."
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Catalog
  alias GoodBase.{CatalogContributions, DomainExtensions, WebMCP}
  alias GoodBase.WebMCP.{Provider, Schema}

  @doc "Returns no tools if any provider is malformed or names collide."
  @spec available(Scope.t() | nil, [String.t()], [String.t()]) :: [map()]
  def available(scope, allowed, writes) do
    config = Application.get_env(:goodbase, WebMCP, [])
    writes = if config[:writes_enabled] === true, do: writes, else: []

    if config[:enabled] === true and interactive?(scope) do
      tools!()
      |> Enum.filter(&permitted?(&1, scope, allowed, writes))
      |> Enum.sort_by(& &1.name)
    else
      []
    end
  catch
    _, _ -> []
  end

  defp permitted?(tool, scope, allowed, writes) do
    names = if tool.read_only, do: allowed, else: writes
    tool.name in names and Authorization.can?(scope, tool.permission)
  end

  defp interactive?(
         %Scope{
           impersonator: nil,
           execution: nil,
           user: %{superadmin: false},
           account_user: %{locked_at: nil}
         } = scope
       ),
       do: match?({:membership, id} when is_binary(id), Scope.principal(scope))

  defp interactive?(_), do: false

  @doc "Validates configured and contributed providers before publishing a hook snapshot."
  @spec validate!() :: :ok
  def validate! do
    tools!()
    :ok
  end

  defp tools! do
    configured = DomainExtensions.entries(WebMCP, :providers, :extra_webmcp_components)
    CatalogContributions.validate!("webmcp.tools", configured)
    modules = configured ++ CatalogContributions.entries("webmcp.tools")
    DomainExtensions.validate!(modules, Provider)
    modules |> Enum.flat_map(&entries/1) |> unique!()
  end

  defp entries(module) do
    tools = module.tools()
    true = is_list(tools)
    Enum.map(tools, &entry(&1, module))
  catch
    _, _ -> raise ArgumentError, "invalid WebMCP tools from #{inspect(module)}"
  end

  defp entry(
         %{
           name: name,
           description: description,
           input_schema: schema,
           permission: permission,
           read_only: read_only
         },
         module
       )
       when is_boolean(read_only) do
    true = String.trim(name) != "" and String.valid?(name)
    true = String.trim(description) != "" and String.valid?(description)
    true = Schema.supported?(schema)
    Catalog.fetch!(permission)

    %{
      name: name,
      description: description,
      input_schema: schema,
      permission: permission,
      provider: module,
      read_only: read_only
    }
  end

  defp unique!(tools) do
    if Enum.uniq_by(tools, & &1.name) != tools, do: raise(ArgumentError, "duplicate WebMCP tool")
    tools
  end
end
