defmodule GoodBase.Runtime.Production.Incidents.Budget do
  @moduledoc "Deployment-first transaction locks, fixed UTC hour counters and storage settlement."
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Storage.{Incident, Quota}

  @doc "All incident transactions take this lock before reading any claim or counter."
  @spec lock(binary()) :: struct()
  def lock(deployment), do: storage(Quota.deployment(deployment), %{deployment: deployment})

  defp storage(query, attrs) do
    Repo.insert!(struct!(Quota, Map.put(attrs, :metric, :storage)),
      on_conflict: :nothing,
      log: false,
      telemetry_event: nil
    )

    Repo.one!(from(q in query, where: q.metric == :storage, lock: "FOR UPDATE"),
      log: false,
      telemetry_event: nil
    )
  end

  defp tenant(row), do: storage(Quota.scoped(row), Map.take(row, [:deployment, :account_id]))

  @doc "Charge full bytes, rate and cooldown once, or roll the entire transaction back."
  @spec reserve(struct(), struct(), map()) :: :ok
  def reserve(total, row, limits) do
    account = tenant(row)
    check_retention(row)
    check_pending(row, limits)
    check_storage(total, limits.deployment_incidents, limits.deployment_storage_bytes, row)
    check_storage(account, limits.account_incidents, limits.account_storage_bytes, row)
    cooldown(row)

    hour(
      total,
      Quota.deployment(row.deployment),
      row.reserved_at,
      limits.deployment_captures_per_hour
    )

    hour(account, Quota.scoped(row), row.reserved_at, limits.account_captures_per_hour)
    adjust([total, account], 1, row.reserved_bytes)
  end

  defp check_retention(row) do
    deadline = DateTime.add(row.reserved_at, -300)

    overdue =
      from(i in Incident, where: i.deployment == ^row.deployment and i.expires_at <= ^deadline)

    if Repo.exists?(overdue, log: false, telemetry_event: nil), do: Repo.rollback(:sweep_overdue)
  end

  defp check_pending(row, limits) do
    pending =
      from(i in Incident,
        where:
          i.deployment == ^row.deployment and
            i.runtime_id == ^row.runtime_id and i.state == :pending
      )

    scoped = from(i in pending, where: i.account_id == ^row.account_id)

    if Repo.aggregate(pending, :count, log: false, telemetry_event: nil) >= limits.node_captures or
         Repo.aggregate(scoped, :count, log: false, telemetry_event: nil) >=
           limits.account_captures,
       do: Repo.rollback(:busy)
  end

  defp check_storage(counter, count, bytes, row) do
    if counter.count >= count or counter.bytes + row.reserved_bytes > bytes,
      do: Repo.rollback(:storage_full)
  end

  defp cooldown(row) do
    query =
      from(q in Quota.scoped(row), where: q.metric == :cooldown and q.rule_id == ^row.rule_id)

    query =
      if row.action,
        do: where(query, [q], q.action == ^row.action),
        else: where(query, [q], is_nil(q.action))

    counter =
      Repo.one(query, log: false, telemetry_event: nil) ||
        struct!(Quota, Map.take(row, [:deployment, :account_id, :rule_id, :action]))

    window(counter, :cooldown, row.reserved_at, 60, 1)
  end

  defp hour(scope, query, now, limit) do
    counter =
      Repo.one(from(q in query, where: q.metric == :captures), log: false, telemetry_event: nil) ||
        %Quota{deployment: scope.deployment, account_id: scope.account_id}

    start = %{now | minute: 0, second: 0, microsecond: {0, 6}}
    window(counter, :captures, start, 3600, limit)
  end

  defp window(counter, metric, start, seconds, limit) do
    active = counter.expires_at && DateTime.before?(start, counter.expires_at)
    count = if active, do: counter.count, else: 0

    if count >= limit,
      do: Repo.rollback(if(metric == :cooldown, do: :cooldown, else: :hourly_limit))

    counter
    |> Ecto.Changeset.change(
      metric: metric,
      count: count + 1,
      window_start: start,
      expires_at: DateTime.add(start, seconds)
    )
    |> Repo.insert_or_update!(log: false, telemetry_event: nil)
  end

  @doc "Sealing returns unused bytes. Abandonment and expiry also release the slot."
  @spec settle(struct(), struct(), non_neg_integer()) :: :ok
  def settle(_, %{state: :abandoned}, 0), do: :ok

  def settle(total, row, bytes) do
    adjust(
      [total, tenant(row)],
      if(bytes == 0, do: -1, else: 0),
      bytes - (row.reserved_bytes || row.encoded_bytes)
    )
  end

  @doc "Release one active charge per claim under the deployment lock, grouped by account."
  @spec release(struct(), [struct()]) :: :ok
  def release(total, rows) do
    rows
    |> Enum.reject(&(&1.state == :abandoned))
    |> Enum.group_by(& &1.account_id)
    |> Enum.each(fn {_, claims} ->
      bytes = Enum.sum_by(claims, &(&1.reserved_bytes || &1.encoded_bytes))
      adjust([total, tenant(hd(claims))], -length(claims), -bytes)
    end)
  end

  defp adjust(scopes, count, bytes) do
    Enum.each(scopes, fn scope ->
      {1, _} =
        Repo.update_all(
          from(q in Quota, where: q.id == ^scope.id),
          [inc: [count: count, bytes: bytes]],
          log: false,
          telemetry_event: nil
        )
    end)
  end
end
