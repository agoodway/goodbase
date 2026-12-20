defmodule GoodBase.Webhooks.Inbound.ExecutionResolver do
  @moduledoc """
  `GoodBase.Authorization.Execution` resolver for account inbound actions.

  The execution reference is a stored event ID. Each lookup reloads the event,
  the grant it was accepted under, and the endpoint, and returns that grant's
  service account, generation and permission ceiling. A revoked grant, a handler
  change or a mismatched owner resolves to a non-active grant, which core denies.

  Register it alongside any product resolvers:

      config :goodbase, GoodBase.ServiceAccounts,
        resolvers: [inbound_webhooks: GoodBase.Webhooks.Inbound.ExecutionResolver]
  """
  @behaviour GoodBase.Authorization.Execution

  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts
  alias GoodBase.Webhooks.Inbound.{Action, Catalog, Endpoint, Event, Grant}

  @doc "The resolver key this module is registered under, or nil."
  @spec key() :: atom() | nil
  def key do
    :goodbase
    |> Application.get_env(ServiceAccounts, [])
    |> Keyword.get(:resolvers, [])
    |> Enum.find_value(fn {key, mod} -> if mod == __MODULE__, do: key end)
  end

  @impl true
  def resolve_execution(event_id) do
    with {:ok, ^event_id} <- Ecto.UUID.cast(event_id),
         {event, grant, endpoint} <- load(event_id) do
      {ceiling, status} = resolve_authority(event, grant, endpoint)

      {:ok,
       %{
         account_id: grant.account_id,
         principal:
           {:service_account, grant.service_account_id, grant.service_account_generation},
         ceiling: ceiling,
         grant_id: grant.id,
         generation: grant.service_account_generation,
         purpose: "inbound webhook #{grant.handler}",
         constraints: %{endpoint_id: grant.endpoint_id, handler: grant.handler},
         status: status
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  @impl true
  def authorize_resource(scope, name, _resource, _constraints) do
    if MapSet.member?(scope.permissions, name), do: :ok, else: {:error, :unauthorized}
  end

  defp load(event_id) do
    Repo.one(
      from ev in Event,
        join: g in Grant,
        on: g.id == ev.grant_id and g.endpoint_id == ev.endpoint_id,
        join: ep in Endpoint,
        on: ep.id == ev.endpoint_id,
        where: ev.id == ^event_id,
        select: {ev, g, ep}
    )
  end

  defp resolve_authority(event, grant, endpoint) do
    with {:ok, mod} <- Catalog.fetch_for_scope(grant.handler, :account),
         true <- Action.action?(mod) do
      declared = Action.permissions(mod)
      declared_set = MapSet.new(declared)
      ceiling = Enum.filter(grant.permissions, &MapSet.member?(declared_set, &1))

      covers_action? =
        declared != [] and MapSet.subset?(declared_set, MapSet.new(grant.permissions))

      status =
        if is_nil(grant.revoked_at) and event.account_id == grant.account_id and
             event.handler == grant.handler and endpoint.handler == grant.handler and
             covers_action?,
           do: :active,
           else: :revoked

      {ceiling, status}
    else
      _ -> {grant.permissions, :revoked}
    end
  end
end
