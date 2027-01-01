defmodule GoodBase.Runtime.Production.IncidentService.Reader do
  @moduledoc "Tenant-scoped durable reads. The writer and original lease need not exist."
  import Ecto.Query
  alias GoodBase.Repo

  alias GoodBase.Runtime.Production.{
    Fields,
    OperationDrops,
    OperationFilters,
    Policy,
    TenantGrant
  }

  alias GoodBase.Runtime.Production.IncidentService.{Cursor, Examples, Links, Projection}
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink, PolicyPin}

  @db [log: false, telemetry_event: nil, timeout: 750]
  # Policy's hard account_incidents ceiling. A lowered limit can leave older rows above it.
  @account_incidents 50

  @doc "Validate the operation and page, then check visibility again after projecting."
  @spec read(map(), TenantGrant.grant(), map()) :: {:ok, map()} | {:error, atom()}
  def read(state, grant, args) do
    now = time()

    with true <- allowed?(state.ctx, grant, now),
         {:ok, rows, reply} <- fetch(grant.binding.operation, state, grant, args, now),
         true <- visible?(state.ctx, grant, rows, time()) do
      {:ok, reply}
    else
      false -> {:error, :not_found}
      error -> error
    end
  catch
    :throw, :incompatible_version -> {:error, :incompatible_version}
    _, _ -> {:error, :store_unavailable}
  end

  defp time do
    [[now]] = Repo.query!("SELECT statement_timestamp() AT TIME ZONE 'UTC'", [], @db).rows
    DateTime.from_naive!(now, "Etc/UTC")
  end

  defp allowed?(ctx, %{actor: actor, binding: %{runtime_id: nil} = b, policy: pin} = grant, now)
       when actor in [:human, :agent] do
    with true <- pin == ctx.pin and b.deployment == pin.deployment,
         {:ok, _} <- Policy.account(ctx.policy, pin, b.account_id) do
      not DateTime.before?(now, grant.issued_at) and DateTime.before?(now, grant.expires_at) and
        ctx.sources.pin.() == pin
    else
      _ -> false
    end
  end

  defp allowed?(_, _, _), do: false

  defp visible?(ctx, grant, rows, now) do
    Enum.all?(rows, &(TenantGrant.visible(grant, ctx.pin, &1.id, &1, now) == :ok))
  end

  defp fetch(:incident, state, grant, %{"id" => id} = args, now) when map_size(args) == 1 do
    with true <- Fields.id?(id, "inc_"),
         %Incident{} = row <- Repo.get(Incident.visible(grant.binding), id, @db),
         true <- visible?(state.ctx, grant, [row], now) do
      {:ok, [row], Projection.detail(row, state.links, now)}
    else
      false -> {:error, :invalid_request}
      nil -> missing(grant.binding, id)
    end
  end

  defp fetch(:incidents, state, grant, args, now) when is_map(args) and map_size(args) <= 4 do
    args = Map.put_new(args, "limit", 10)

    with true <- Enum.all?(args, &filter?/1),
         {:ok, page} <- Cursor.open(state.key, grant, args, now),
         {:ok, query} <- base(state.links, grant.binding, args["occurrence"]) do
      list(state, grant, args, page, query, now)
    else
      false -> {:error, :invalid_request}
      error -> error
    end
  end

  defp fetch(:operation_examples, state, grant, args, now) do
    with {:ok, filters} <- OperationFilters.parse(args, now),
         {:ok, page} <- Cursor.open(state.key, grant, filters, now),
         {:ok, rows} <- snapshot(grant.binding, page.as_of),
         true <- visible?(state.ctx, grant, rows, now) do
      window = Examples.searchable(filters, page.as_of, state.ctx.limits.retention_seconds)
      gaps = coverage(state, grant.binding, filters, window, page.as_of)
      {shown, reply} = Examples.page(rows, filters, page, window, gaps)
      {:ok, shown, reply}
    end
  end

  defp fetch(_, _, _, _, _), do: {:error, :invalid_request}

  defp coverage(state, binding, filters, window, as_of) do
    %{policy: policy, pin: pin} = state.ctx
    {:ok, account} = Policy.account(policy, pin, binding.account_id)
    operation = {filters["operation"], String.to_integer(filters["revision"])}
    captures = Policy.captures(account)
    others = for {action, other} <- captures, other != operation, do: action

    %{
      generation: pin.generation,
      captures: captures,
      dropped?:
        OperationDrops.dropped?(
          state.operation_drops,
          binding.account_id,
          {operation, filters["build"]},
          window,
          as_of
        ),
      incomplete?: uncertain?(binding, {pin.generation, others}, window, as_of)
    }
  end

  defp uncertain?(_, _, nil, _), do: false

  defp uncertain?(binding, {generation, others}, {start, _}, as_of) do
    # A claim has neither a build nor a callback start until it seals. Check only
    # existence, including claims that sealed after the page watermark.
    claims =
      from(i in Incident.scoped(binding),
        where:
          i.projection == "prod-operation-v1" and i.schema_version == "runtime.production.v1",
        where: i.generation != ^generation or is_nil(i.action) or i.action not in ^others,
        where: i.reserved_at <= ^as_of and i.triggered_at >= ^start,
        where: i.state in [:pending, :abandoned] or i.sealed_at > ^as_of,
        where: i.expires_at > fragment("statement_timestamp() AT TIME ZONE 'UTC'")
      )

    earlier_policy =
      from(p in PolicyPin,
        where: p.deployment == ^binding.deployment and p.retention_uncertain_before > ^start
      )

    Repo.exists?(claims, @db) or Repo.exists?(earlier_policy, @db)
  end

  defp snapshot(binding, as_of) do
    query =
      from(i in Incident.visible(binding),
        where: i.sealed_at <= ^as_of,
        limit: ^(@account_incidents + 1)
      )

    rows = Repo.all(query, @db)
    if length(rows) > @account_incidents, do: {:error, :store_unavailable}, else: {:ok, rows}
  end

  defp missing(binding, id) do
    incompatible =
      from(i in Incident.scoped(binding),
        where: i.id == ^id and i.state == :sealed,
        where: i.expires_at > fragment("statement_timestamp() AT TIME ZONE 'UTC'"),
        where:
          i.projection not in ^Incident.projections() or
            i.schema_version != "runtime.production.v1"
      )

    if Repo.exists?(incompatible, @db),
      do: {:error, :incompatible_version},
      else: {:error, :not_found}
  end

  defp filter?({"limit", n}), do: n in 1..25
  defp filter?({"cursor", token}), do: is_binary(token)
  defp filter?({"action", action}), do: Fields.label?(action)
  defp filter?({"occurrence", id}), do: Fields.uuid?(id)
  defp filter?(_), do: false

  defp base(_, binding, nil), do: {:ok, Incident.visible(binding)}

  defp base(links, binding, id) do
    tenant = Map.take(binding, [:deployment, :account_id])

    case Links.reverse(links, tenant, id) do
      :ok -> {:ok, from(i in subquery(IncidentLink.reverse(tenant, "local", id)))}
      :not_found -> {:error, :not_found}
      :unsupported -> {:error, :invalid_request}
    end
  end

  defp list(state, grant, args, page, query, now) do
    query =
      query
      |> where([i], i.sealed_at <= ^page.as_of)
      |> action(args["action"])
      |> before(page.before)

    entries =
      Repo.all(
        from(i in query,
          order_by: [desc: i.sealed_at, desc: i.id],
          limit: ^args["limit"],
          select: {i, over(count())}
        ),
        @db
      )

    {rows, counts} = Enum.unzip(entries)
    count = List.first(counts, 0)

    if visible?(state.ctx, grant, rows, now) do
      next = Cursor.next(page, List.last(rows), count - length(rows))
      expired = page.remaining != nil and page.remaining > count
      suppression = suppression(state, grant.binding.account_id, now)
      reply = Projection.page(rows, state.links, page.as_of, next, expired, suppression)
      verify_occurrence(args["occurrence"], rows, reply)
    else
      {:error, :not_found}
    end
  end

  defp verify_occurrence(nil, rows, reply), do: {:ok, rows, reply}

  defp verify_occurrence(id, rows, reply) do
    if Enum.all?(reply.data["incidents"], &(&1["attachment"]["occurrence_id"] == id)),
      do: {:ok, rows, reply},
      else: {:error, :not_found}
  end

  defp suppression(state, id, now) do
    {count, reason} = Map.get(state.suppression, id, {nil, nil})

    %{
      "count" => count,
      "last_reason" => if(reason, do: Atom.to_string(reason)),
      "window" => [DateTime.to_iso8601(state.since), DateTime.to_iso8601(now)]
    }
  end

  defp before(q, nil), do: q

  defp before(q, {stamp, id}),
    do: where(q, [i], i.sealed_at < ^stamp or (i.sealed_at == ^stamp and i.id < ^id))

  defp action(q, nil), do: q
  defp action(q, "other"), do: where(q, [i], is_nil(i.action))
  defp action(q, value), do: where(q, [i], i.action == ^value)
end
