defmodule GoodBase.Runtime.Production.Reads.Admission do
  @moduledoc "Shared database-clock minute budgets and expiring account reservations."
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Storage.{PolicyPin, Quota}
  alias GoodBase.Runtime.Production.TenantGrant

  @doc "Charge all three rates and reserve an account slot in one transaction."
  @spec acquire(TenantGrant.grant(), map()) :: {:ok, struct()} | {:error, atom()}
  def acquire(grant, limits) do
    Repo.transaction(
      fn ->
        reader = grant.binding
        deployment = Map.take(reader, [:deployment])
        tenant = Map.put(deployment, :account_id, reader.account_id)
        # Each login has its own budget, and so does each superadmin on a page.
        grant_scope = Map.put(tenant, :grant_id, reader.grant_id || reader.user_id)
        query = lock(PolicyPin.binding_for(reader.deployment), "FOR SHARE")

        if Repo.one(query, log: false, telemetry_event: nil) !== grant.policy,
          do: Repo.rollback(:policy_unavailable)

        now =
          Repo.one!(
            from(p in PolicyPin,
              where: p.deployment == ^reader.deployment,
              select: fragment("clock_timestamp() AT TIME ZONE 'UTC'")
            ),
            log: false,
            telemetry_event: nil
          )

        now = DateTime.from_naive!(now, "Etc/UTC")
        minute = %{now | second: 0, microsecond: {0, 6}}
        charge(deployment, minute, limits.deployment_reads_per_minute)
        charge(tenant, minute, limits.account_reads_per_minute)
        charge(grant_scope, minute, limits.grant_reads_per_minute)
        charge(tenant, now, limits.account_reads, :concurrent_reads)
      end,
      log: false,
      telemetry_event: nil
    )
  catch
    _, _ -> {:error, :store_unavailable}
  end

  defp charge(scope, start, limit, metric \\ :reads) do
    expiry = DateTime.add(start, if(metric == :reads, do: 60, else: 2))

    row =
      struct!(Quota, Map.merge(scope, %{metric: metric, window_start: start, expires_at: expiry}))

    Repo.insert!(row, on_conflict: :nothing, log: false, telemetry_event: nil)

    query =
      from(q in Quota,
        where: q.deployment == ^row.deployment and q.metric == ^metric,
        lock: "FOR UPDATE"
      )

    current =
      query
      |> account(row.account_id)
      |> grant(row.grant_id)
      |> Repo.one!(log: false, telemetry_event: nil)

    active = DateTime.before?(start, current.expires_at)
    count = if active, do: current.count, else: 0
    if count >= limit, do: Repo.rollback(:rate_limited)
    window = if active, do: current.window_start, else: start
    expires = Enum.max([current.expires_at, expiry], DateTime)

    current
    |> Ecto.Changeset.change(count: count + 1, window_start: window, expires_at: expires)
    |> Repo.update!(log: false, telemetry_event: nil)
  end

  defp account(query, nil), do: where(query, [q], is_nil(q.account_id))
  defp account(query, id), do: where(query, [q], q.account_id == ^id)
  defp grant(query, nil), do: where(query, [q], is_nil(q.grant_id))
  defp grant(query, id), do: where(query, [q], q.grant_id == ^id)

  @doc "A late release cannot decrement a newer reservation window."
  @spec release(struct()) :: :ok
  def release(slot) do
    query =
      from(q in Quota,
        where:
          q.id == ^slot.id and q.metric == :concurrent_reads and
            q.window_start == ^slot.window_start and q.count > 0
      )

    Repo.update_all(query, [inc: [count: -1]], log: false, telemetry_event: nil)
    :ok
  catch
    _, _ -> :ok
  end
end
