defmodule GoodBase.AccountProfiles.MCPOperations do
  @moduledoc """
  Account tool inventory and per-dispatch metering. The endpoint preflights
  entire batches, then Arbor invokes this middleware once per dispatched item.
  Catalog reads, permission checks and the operator server never debit usage.
  """
  @behaviour GoodBase.AccountProfiles.Operation
  @behaviour Arbor.MCP.Server.Middleware
  alias GoodBase.AccountProfiles.{Definition, Exposure, Operation, Query, Resolver, Store}
  alias GoodBase.{MCP, Usage}
  alias GoodBase.MCP.{Context, Policy}

  @impl GoodBase.AccountProfiles.Operation
  def operations do
    if MCP.enabled?(), do: descriptors(Policy.inventory()), else: []
  end

  defp descriptors(rules) do
    for {name, rule} <- rules,
        not rule.superadmin,
        not content?(name) do
      %Operation{
        surface: :mcp,
        id: name,
        group: group(rule.permission),
        write: rule.scope != "mcp:read",
        scopes: [rule.scope]
      }
    end
  end

  defp content?(name), do: String.contains?(name, "://") or String.starts_with?(name, "prompt:")

  defp group(nil), do: "core"
  defp group("plugin:" <> permission), do: "plugin:" <> group(permission)
  defp group(permission), do: permission |> String.split(":", parts: 2) |> hd()

  @doc "One authoritative snapshot per catalog or batch, including linked app views."
  def disabled(rules, scope), do: visibility(rules, scope).hidden

  @doc "Resolve content, tools and skill reads from the same policy layers."
  def visibility(rules, %{account: %{id: id}}) when is_binary(id) do
    layers = Store.layers(id, DateTime.utc_now())
    hidden = for op <- descriptors(rules), not allowed?(op, layers), into: MapSet.new(), do: op.id
    hidden = if MapSet.size(hidden) == 0, do: hidden, else: hide_views(hidden)

    hidden =
      for {name, rule} <- rules,
          not rule.superadmin,
          content?(name),
          not exposed?("mcp.group.#{group(rule.permission)}", rule.scope, layers),
          into: hidden,
          do: name

    %{hidden: hidden, skills: exposed?("mcp", "mcp:read", layers)}
  end

  def visibility(_rules, _scope), do: %{hidden: MapSet.new(), skills: true}

  defp exposed?(key, scope, layers) do
    case Resolver.decide(Definition.access(key), layers) do
      {:ok, %{value: "allow"}} -> true
      {:ok, %{value: "read_only"}} -> scope == "mcp:read"
      _ -> false
    end
  end

  defp allowed?(op, layers) do
    case Resolver.decide(Definition.operation(op), layers) do
      {:ok, decision} -> Exposure.allowed?(decision, op)
      _ -> false
    end
  end

  defp hide_views(hidden) do
    tools = MCP.Server.catalog(MCP.server(), MCP.components()).tools
    links = Enum.group_by(tools, &view_uri/1, & &1.name)

    for {uri, names} <- links,
        is_binary(uri),
        Enum.all?(names, &MapSet.member?(hidden, &1)),
        into: hidden,
        do: uri
  end

  defp view_uri(%{_meta: meta}) when is_map(meta) do
    ui = meta[:ui] || meta["ui"] || %{}
    ui["resourceUri"] || ui[:resourceUri] || meta["ui/resourceUri"] || meta[:"ui/resourceUri"]
  end

  defp view_uri(_), do: nil

  @impl Arbor.MCP.Server.Middleware
  def call(%{method: "tools/call", params: %{"name" => name}} = request, next, MCP.Runtime) do
    with %Context{scope: %{account: %{id: id}}} = ctx <- request.context.application_context,
         true <- Policy.callable?(Policy.rules(), name, ctx),
         {:ok, _} <- meter(id, name) do
      next.(request)
    else
      {:error, :limit_exceeded} ->
        {:error, %{"code" => -32_003, "message" => "MCP usage limit reached"}}

      _ ->
        {:error, %{"code" => -32_003, "message" => "Tool unavailable"}}
    end
  end

  def call(request, next, _runtime), do: next.(request)

  defp meter(id, name) do
    if name in Query.account_actions(),
      do: {:ok, :exempt},
      else: Usage.dispatch(id, "usage.mcp")
  end
end
