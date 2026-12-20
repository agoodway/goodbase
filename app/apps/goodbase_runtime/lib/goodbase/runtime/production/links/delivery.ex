defmodule GoodBase.Runtime.Production.Links.Delivery do
  @moduledoc "Bounded durable delivery of sealed local attachments."
  import Ecto.Query
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.{Collection, Lease}
  alias GoodBase.Runtime.Production.{Audit, Fields, Policy}
  alias GoodBase.Runtime.Production.Links.Binding
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink, PolicyPin}

  @db [log: false, telemetry_event: nil, timeout: 500]
  @trigger ~w(deployment account_id runtime_id rule_id observation_id trigger_event_id link)a
  @header @trigger ++ ~w(id generation sealed_at expires_at triggered_at action epoch root_id)a
  @schedule [1, 5, 20]

  @doc "Scan one worker batch. Recheck the candidate and attempt number under row locks."
  @spec scan(map()) :: :ok
  def scan(ctx) do
    candidates =
      Repo.all(
        from([i, l] in due(ctx),
          order_by: l.due_at,
          limit: ^ctx.limits.attachment_workers,
          select: {i.id, l.attempts}
        ),
        @db
      )

    candidates
    |> Task.async_stream(&transaction(ctx, &1, :attach),
      max_concurrency: ctx.limits.attachment_workers,
      timeout: ctx.limits.attachment_ms,
      on_timeout: :kill_task
    )
    |> Stream.zip(candidates)
    |> Enum.each(fn
      {{:ok, :retry}, candidate} -> transaction(ctx, candidate, :retry)
      {{:exit, _}, candidate} -> transaction(ctx, candidate, :retry)
      _ -> :ok
    end)
  catch
    _, _ -> :ok
  end

  defp due(ctx) do
    accounts = active_accounts(ctx.leases)

    from(i in Incident,
      join: l in IncidentLink,
      on: l.incident_id == i.id and l.account_id == i.account_id and l.deployment == i.deployment,
      where:
        l.sink == "local" and l.state == :pending and
          l.due_at <= fragment("statement_timestamp() AT TIME ZONE 'UTC'"),
      where:
        i.deployment == ^ctx.pin.deployment and i.account_id in ^accounts and
          i.generation == ^ctx.pin.generation,
      where: i.state == :sealed,
      where: i.schema_version == "runtime.production.v1",
      where: i.projection == "prod-v1",
      where:
        i.account_id in subquery(from(a in Account, where: a.status == :active, select: a.id)),
      where: i.expires_at > fragment("statement_timestamp() AT TIME ZONE 'UTC'")
    )
  end

  defp active_accounts(leases) do
    for {id, pid} <- leases, is_pid(pid), Process.alive?(pid), do: id
  end

  defp transaction(ctx, candidate, operation) do
    opts = Keyword.put(@db, :timeout, ctx.limits.attachment_ms)

    case Repo.transact(fn -> locked(ctx, candidate, operation) end, opts) do
      {:ok, _} -> :ok
      {:error, reason} when reason in [:forbidden, :audit_unavailable, :expired] -> :ok
      _ -> :retry
    end
  catch
    _, _ -> :retry
  end

  defp locked(ctx, {id, attempt}, operation) do
    query =
      from([i, l] in due(ctx),
        where: i.id == ^id and l.attempts == ^attempt,
        select: {map(i, ^@header), l},
        lock: "FOR UPDATE SKIP LOCKED"
      )

    case Repo.one(query, @db) do
      nil -> {:ok, :skipped}
      {row, link} -> deliver(ctx, row, link, operation)
    end
  end

  defp deliver(ctx, row, link, operation) do
    grant = authorize(ctx, row)
    deadline = DateTime.add(row.sealed_at, 30)

    start = now()
    if not DateTime.before?(start, row.expires_at), do: Repo.rollback(:expired)

    result =
      cond do
        not DateTime.before?(start, deadline) -> :expired
        operation == :retry -> :failed
        true -> attach(ctx, row)
      end

    changes = transition(result, row, link.attempts)
    Repo.update!(Ecto.Changeset.change(link, changes), @db)

    with :ok <- Audit.transition({:attachment, changes.state}, grant, row.id) do
      ensure_lease(ctx, row.account_id)
      time = now()

      if not DateTime.before?(time, row.expires_at) or
           (result != :expired and not DateTime.before?(time, deadline)),
         do: Repo.rollback(:expired)

      {:ok, changes.state}
    end
  end

  defp authorize(ctx, row) do
    sources = %{
      pin: fn -> Repo.one(lock(PolicyPin.binding_for(row.deployment), "FOR SHARE"), @db) end,
      account: fn id ->
        Repo.get(
          from(a in Account, select: struct(a, [:id, :status]), lock: "FOR SHARE"),
          id,
          @db
        )
      end,
      ledger_ready: &Audit.ready/0
    }

    with {:ok, grant} <- Collection.capture(ctx.policy, Map.take(row, @trigger), sources),
         {:ok, account} <- Policy.account(ctx.policy, ctx.pin, row.account_id),
         rule when is_map(rule) <- Enum.find(account.rules, &(&1.id == row.rule_id)),
         true <- Map.get(rule, :action, row.action) == row.action do
      ensure_lease(ctx, row.account_id)
      grant
    else
      _ -> Repo.rollback(:forbidden)
    end
  end

  defp ensure_lease(ctx, id) do
    unless Lease.valid?(ctx.leases[id], ctx.pin, id), do: Repo.rollback(:forbidden)
  end

  defp attach(ctx, row) do
    tenant = Map.take(row, [:deployment, :account_id])
    modes = Binding.capabilities(Binding.new(ctx, tenant), tenant)

    if is_list(modes) and row.link in modes do
      request = %{
        incident_id: row.id,
        rule_id: row.rule_id,
        triggered_at: row.triggered_at,
        target: target(row)
      }

      case ctx.sink.attach(tenant, request) do
        {:linked, id} -> confirm(ctx.sink, tenant, row.id, id)
        state when state in [:unavailable, :pending, :unmatched, :removed] -> state
        _ -> Repo.rollback(:failed)
      end
    else
      :unavailable
    end
  end

  defp target(%{link: :local_performance, action: action}), do: {:local_performance, action}

  defp target(%{link: :existing} = row),
    do: {:existing, Map.take(row, [:runtime_id, :epoch, :root_id, :trigger_event_id])}

  defp confirm(sink, tenant, incident, id) do
    with true <- Fields.uuid?(id),
         {:linked, ^id} <- sink.status(tenant, incident, id),
         :ok <- sink.reverse_lookup(tenant, id) do
      {:linked, id}
    else
      _ -> Repo.rollback(:failed)
    end
  end

  defp transition(:expired, _, n), do: %{state: :failed, attempts: n, due_at: nil}

  defp transition({:linked, id}, _, n),
    do: %{state: :linked, external_id: id, attempts: n + 1, due_at: nil}

  defp transition(state, row, n) when state in [:failed, :pending] and n < 3,
    do: %{
      state: :pending,
      due_at: DateTime.add(row.sealed_at, Enum.at(@schedule, n)),
      attempts: n + 1
    }

  defp transition(:pending, row, n), do: transition(:unmatched, row, n)
  defp transition(state, _, n), do: %{state: state, attempts: n + 1, due_at: nil}

  defp now do
    [[stamp]] = Repo.query!("SELECT clock_timestamp() AT TIME ZONE 'UTC'", [], @db).rows
    DateTime.from_naive!(stamp, "Etc/UTC")
  end
end
