defmodule GoodBase.Plugins.Access do
  @moduledoc """
  Pins an admitted native operation to its caller and activation.

  The caller is a member or, for API routers and MCP components only, a
  service account with its own credential. Other kinds are for people.
  Recheck inside the permission transaction for writes and before delayed effects.
  """
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Authorization, Plugins}
  alias GoodBase.Plugins.{Activation, Registration}

  @opaque ref :: {Scope.t(), Registration.t(), String.t(), String.t(), term()}

  @doc "Requires a current grant and an exact match in the published installation."
  @spec authorize(term(), Registration.t(), String.t()) :: {:ok, ref()} | {:error, :unavailable}
  def authorize(
        %Scope{execution: nil} = scope,
        %Registration{plugin_id: id, capability: cap} = row,
        permission
      )
      when is_binary(cap) and is_binary(permission) do
    with {:ok, member} <- caller(scope, row.kind),
         %{registrations: rows, contract_id: contract} <- Plugins.catalog().by_id[id],
         true <- row in rows and Map.get(row.options, :permission, permission) == permission,
         {:ok, resolved} <-
           Authorization.authorize(scope, permission, %{
             plugin_id: id,
             operation: cap,
             channel: row.kind
           }),
         true <- member_id(resolved.account_user) == member,
         {:ok, pin} <- Activation.pin(scope.account.id, id, cap) do
      {:ok, {scope, row, permission, contract, pin}}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def authorize(_, _, _), do: {:error, :unavailable}

  # A service account has no membership to match.
  defp caller(scope, kind) do
    case Scope.principal(scope) do
      {:membership, id} -> {:ok, id}
      {:service_account, _, _} when kind in [:api_router, :mcp_component] -> {:ok, nil}
      _ -> :error
    end
  end

  defp member_id(nil), do: nil
  defp member_id(%{id: id}), do: id

  @doc "Matches a binding invalidation against a pinned operation."
  @spec matches?(ref(), term(), term()) :: boolean()
  def matches?({scope, row, _, _, _}, account, plugin),
    do: scope.account.id == account and row.plugin_id == plugin

  @doc "Rechecks authority without accepting a replacement generation or contract."
  @spec current?(term()) :: boolean()
  def current?({scope, row, permission, _, _} = ref),
    do: authorize(scope, row, permission) == {:ok, ref}

  def current?(_), do: false

  @doc "Rechecks authority against a refreshed `scope` without accepting a replacement generation or contract."
  @spec current?(term(), term()) :: boolean()
  def current?({_old_scope, row, permission, contract, pin}, scope) do
    match?(
      {:ok, {_refreshed, ^row, ^permission, ^contract, ^pin}},
      authorize(scope, row, permission)
    )
  end

  def current?(_, _), do: false
end
