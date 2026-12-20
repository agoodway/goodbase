defmodule GoodBase.Webhooks.Inbound.ActionAuthority do
  @moduledoc """
  Resolves the execution scope an inbound action runs with for a stored event.

  Installation events run with `scope: nil` and no implicit authority. Account
  events run as the service account of the grant the event was accepted under,
  loaded through `GoodBase.Authorization.Execution` on every attempt. They never
  fall back to the endpoint's current grant, its creator or a replay operator.
  A missing, revoked or stale grant fails permanently; a temporary lookup
  failure is retried.
  """

  alias GoodBase.Authorization
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Action, ExecutionResolver, Grant}

  @doc "Returns the `context.scope` for `event`, or a handler error."
  @spec scope_for(module(), map()) ::
          {:ok, GoodBase.Accounts.Scope.t() | nil}
          | {:error, :permanent, String.t()}
          | {:error, String.t()}
  def scope_for(_module, %{account_id: nil}), do: {:ok, nil}

  def scope_for(module, %{account_id: account_id, grant_id: grant_id, id: event_id})
      when is_binary(grant_id) do
    with key when is_atom(key) and not is_nil(key) <- ExecutionResolver.key(),
         %Grant{} = grant <- Repo.get(Grant, grant_id) do
      principal = {:service_account, grant.service_account_id, grant.service_account_generation}

      case Authorization.load_execution_scope(account_id, principal, {key, event_id}) do
        {:ok, scope} -> require_permissions(scope, Action.permissions(module))
        {:error, :unavailable} -> {:error, "execution authority temporarily unavailable"}
        {:error, _denied} -> denied()
      end
    else
      nil -> denied()
    end
  end

  def scope_for(_module, _event), do: denied()

  defp require_permissions(scope, permissions) do
    if permissions != [] and Enum.all?(permissions, &MapSet.member?(scope.permissions, &1)),
      do: {:ok, scope},
      else: denied()
  end

  defp denied,
    do: {:error, :permanent, "the event's service account grant no longer authorizes this action"}
end
