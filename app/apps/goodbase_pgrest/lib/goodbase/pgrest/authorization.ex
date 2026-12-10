defmodule GoodBase.PgRest.Authorization do
  @moduledoc """
  Default `PgRest.Authorization` policy for Goodbase.

  Enforces both Goodbase access layers on every touched resource (root, embeds,
  spreads, junctions, write read-channels) and every RPC function:

    1. **API key scope:** `:read` and `:explain` require `"api:read"`; `:create`,
       `:update`, and `:delete` require `"api:write"`. Write does not imply read.
    2. **Member permission:** Checked via `GoodBase.Authorization.Rule.permitted?/2`
       against the caller's loaded `GoodBase.Accounts.Scope`.

  Fails closed for unauthenticated contexts, resources without
  `GoodBase.PgRest.Resource` metadata, undeclared operations, and introspected
  functions not listed in `config :goodbase_pgrest, :function_permissions`.
  """

  @behaviour PgRest.Authorization

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Rule
  alias GoodBase.PgRest.Config

  @read_operations [:read, :explain]
  @write_operations [:create, :update, :delete]

  @impl PgRest.Authorization
  def authorize(_conn, target, operation, %{
        scope: %Scope{} = scope,
        api_key: %{scopes: key_scopes}
      })
      when is_list(key_scopes) do
    case rule_for(target, operation) do
      {:ok, %Rule{} = rule} -> check_rule(rule, key_scopes, scope)
      :deny -> {:error, "Forbidden"}
    end
  end

  def authorize(_conn, _target, _operation, _context), do: {:error, "Authentication required"}

  defp check_rule(rule, key_scopes, scope) do
    cond do
      not Rule.scope_granted?(rule, key_scopes) ->
        {:error, "API key lacks required scope: #{rule.scope}"}

      not Rule.permitted?(rule, scope) ->
        {:error, "Insufficient permissions"}

      true ->
        :ok
    end
  end

  defp rule_for(resource, operation) when is_atom(resource) do
    with true <- operation in (@read_operations ++ @write_operations),
         true <- Code.ensure_loaded?(resource),
         true <- function_exported?(resource, :__goodbase_pgrest__, 0),
         {:ok, permission} <- Map.fetch(resource.__goodbase_pgrest__().permissions, operation) do
      {:ok, Rule.new("api", scope_kind(operation), permission)}
    else
      _denied -> :deny
    end
  end

  defp rule_for(%PgRest.Function{module: mod} = function, :execute) do
    if is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod) and
         function_exported?(mod, :__goodbase_pgrest_rule__, 0) do
      {:ok, mod.__goodbase_pgrest_rule__()}
    else
      lookup_introspected_rule(function)
    end
  end

  defp rule_for(_target, _operation), do: :deny

  defp lookup_introspected_rule(%PgRest.Function{schema: schema, name: name, params: params}) do
    rules = Config.function_permissions()

    case Map.get(rules, {schema, name, length(params)}) || Map.get(rules, {schema, name}) do
      %Rule{} = rule -> {:ok, rule}
      nil -> :deny
    end
  end

  defp scope_kind(op) when op in @read_operations, do: :read
  defp scope_kind(op) when op in @write_operations, do: :write
end
