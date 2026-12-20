defmodule GoodBase.Runtime.Production.Links.Binding do
  @moduledoc "Live local sink checks for delivery and scoped incident reads."
  import Ecto.Query
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.IncidentSink
  alias GoodBase.Runtime.Production.{Fields, Policy}
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink, PolicyPin}

  @db [log: false, telemetry_event: nil, timeout: 500]

  @doc "Scope a lookup to one tenant without copying readers or other tenants into workers."
  @spec new(map(), IncidentSink.tenant()) :: map() | :unavailable
  def new(ctx, %{deployment: dep, account_id: id} = tenant) when map_size(tenant) == 2 do
    with true <- dep == ctx.pin.deployment and IncidentSink.available?(ctx.sink),
         {:ok, account} <- Policy.account(ctx.policy, ctx.pin, id) do
      %{
        tenant: tenant,
        pin: ctx.pin,
        sink: ctx.sink,
        timeout: ctx.limits.attachment_ms,
        modes: Enum.map(account.rules, & &1.link)
      }
    else
      _ -> :unavailable
    end
  end

  def new(_, _), do: :unavailable

  @doc "Filter the local adapter's capabilities through this tenant's current policy."
  @spec capabilities(map() | :unavailable, IncidentSink.tenant()) ::
          [:existing | :local_performance] | :unavailable
  def capabilities(:unavailable, _), do: :unavailable

  def capabilities(%{tenant: tenant} = ctx, %{deployment: dep, account_id: id} = tenant) do
    with true <- Repo.one(PolicyPin.binding_for(dep), @db) == ctx.pin,
         true <- Repo.exists?(from(a in Account, where: a.id == ^id and a.status == :active), @db),
         modes <- ctx.sink.capabilities(tenant),
         :ok <- IncidentSink.reverse_status(modes, :ok),
         [_ | _] = enabled <-
           Enum.filter(modes, &(&1 in ctx.modes)) do
      enabled
    else
      _ -> :unavailable
    end
  end

  @doc "Verify the scoped local row before asking the sink for a live receipt."
  @spec status(map(), IncidentSink.tenant(), binary()) :: IncidentSink.link()
  def status(ctx, tenant, id) do
    case statuses(ctx, tenant, [id]) do
      {_, %{^id => state}} -> state
      _ -> :unavailable
    end
  end

  @doc "Verify current modes, local associations and exact receipts once per tenant page."
  @spec statuses(map(), IncidentSink.tenant(), [binary()]) :: {list(), map()} | :unavailable
  def statuses(ctx, tenant, ids) do
    with true <- length(ids) in 1..25 and Enum.all?(ids, &Fields.id?(&1, "inc_")),
         modes when is_list(modes) <- capabilities(ctx, tenant) do
      rows = Repo.all(local(tenant, ids, modes), @db)

      receipts =
        for {%{state: :linked} = link, _} <- rows, do: {link.incident_id, link.external_id}

      verified = receipts(ctx.sink, tenant, receipts)

      {modes,
       Map.new(rows, fn {link, overdue} ->
         {link.incident_id, verify(verified, link, overdue)}
       end)}
    else
      _ -> :unavailable
    end
  end

  defp receipts(_, _, []), do: %{}

  defp receipts(sink, tenant, pairs) do
    if function_exported?(sink, :statuses, 2) do
      sink.statuses(tenant, pairs)
    else
      Map.new(pairs, fn {incident, id} -> {incident, sink.status(tenant, incident, id)} end)
    end
  end

  defp local(tenant, ids, modes) do
    from(i in Incident.visible(tenant),
      join: l in IncidentLink,
      on: l.incident_id == i.id and l.deployment == i.deployment and l.account_id == i.account_id,
      where: i.id in ^ids and i.link in ^modes and l.sink == "local",
      select:
        {l,
         fragment(
           "? + interval '30 seconds' <= clock_timestamp() AT TIME ZONE 'UTC'",
           i.sealed_at
         )}
    )
  end

  defp verify(verified, %{state: :linked, external_id: id} = link, _) do
    case verified[link.incident_id] do
      {:linked, ^id} -> {:linked, id}
      :removed -> :removed
      _ -> :unavailable
    end
  end

  defp verify(_, %{state: :pending}, true), do: :failed
  defp verify(_, link, _), do: link.state

  @doc "Require both directions of the same live receipt and a visible parent."
  @spec reverse(map(), IncidentSink.tenant(), binary()) :: :ok | :not_found | :unsupported
  def reverse(ctx, tenant, id) do
    with modes when is_list(modes) <- capabilities(ctx, tenant),
         true <- Fields.uuid?(id),
         :ok <- IncidentSink.reverse_status(modes, ctx.sink.reverse_lookup(tenant, id)),
         {incident, mode} <-
           Repo.one(
             from(i in subquery(IncidentLink.reverse(tenant, "local", id)),
               select: {i.id, i.link}
             ),
             @db
           ),
         true <- mode in modes,
         {:linked, ^id} <- ctx.sink.status(tenant, incident, id) do
      :ok
    else
      result when result in [:unavailable, :unsupported] -> :unsupported
      _ -> :not_found
    end
  end
end
