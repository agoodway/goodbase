defmodule GoodBase.Runtime.Production.Directory.Storage do
  @moduledoc "Tenant-scoped Postgres directory. Only a bound local boot can renew a registration."
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Directory, Policy}
  alias GoodBase.Runtime.Production.Directory.Registration
  alias GoodBase.Runtime.Production.Storage.{NodeRegistration, PolicyPin}

  @doc "Load the operator's current deployment pin without caching it."
  @spec pin(binary()) :: Policy.pin() | :error
  def pin(deployment) do
    Repo.one(PolicyPin.binding_for(deployment), log: false, telemetry_event: nil) || :error
  end

  @doc "Bind registration to this boot and its lease. Read-only callers pass no lease."
  @spec callbacks(binary(), binary(), pid() | nil) :: Directory.store()
  def callbacks(boot, release, lease \\ nil) do
    %{register: &register(&1, boot, release, lease), list: &list/3, fetch: &fetch/2}
  end

  defp register(%{runtime_id: boot, release_id: release} = row, boot, release, lease) do
    case Repo.transaction(fn -> renew(row, lease) end, log: false, telemetry_event: nil) do
      {:ok, :ok} -> :ok
      _ -> :error
    end
  end

  defp register(_, _, _, _), do: :error

  defp renew(row, lease) do
    query = lock(PolicyPin.binding_for(row.deployment), "FOR SHARE")
    active = Repo.one(query, log: false, telemetry_event: nil)

    with %{enabled: true} <- active,
         true <- Lease.valid?(lease, active, row.account_id),
         :ok <-
           Registration.check(row, Registration.scope(active, row.account_id), DateTime.utc_now()) do
      upsert(row)
    else
      _ -> :error
    end
  end

  defp upsert(row) do
    result =
      Repo.query!(
        """
        INSERT INTO runtime_nodes AS n
          (deployment, account_id, runtime_id, release_id, generation, digest, schema_version,
           projection, last_seen_at, expires_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8,
                statement_timestamp() AT TIME ZONE 'UTC',
                (statement_timestamp() AT TIME ZONE 'UTC') + interval '15 seconds')
        ON CONFLICT (deployment, account_id, runtime_id) DO UPDATE SET
          last_seen_at = EXCLUDED.last_seen_at, expires_at = EXCLUDED.expires_at
        WHERE n.release_id = EXCLUDED.release_id AND n.generation = EXCLUDED.generation
          AND n.digest = EXCLUDED.digest
        """,
        [
          row.deployment,
          Ecto.UUID.dump!(row.account_id),
          row.runtime_id,
          row.release_id,
          row.policy.generation,
          row.policy.digest,
          row.schema,
          row.projection
        ],
        log: false,
        telemetry_event: nil
      )

    if result.num_rows == 1, do: :ok, else: :error
  end

  defp timestamp(query) do
    from(n in query,
      select:
        {n, type(fragment("(statement_timestamp() AT TIME ZONE 'UTC')"), :utc_datetime_usec)}
    )
  end

  defp list(scope, boot, limit) do
    query = NodeRegistration.live(scope.policy, scope.account_id)
    query = if boot, do: where(query, [n], n.runtime_id == ^boot), else: query

    rows =
      Repo.all(
        from(n in timestamp(query),
          order_by: [desc: n.last_seen_at, desc: n.runtime_id],
          limit: ^limit
        ),
        log: false,
        telemetry_event: nil
      )

    {:ok, Enum.map(rows, &registration(&1, scope))}
  end

  defp fetch(scope, boot) do
    query =
      from(n in NodeRegistration,
        where:
          n.account_id == ^scope.account_id and
            n.deployment == ^scope.deployment and n.runtime_id == ^boot
      )

    case Repo.one(timestamp(query), log: false, telemetry_event: nil) do
      nil -> :not_found
      row -> {:ok, registration(row, scope)}
    end
  end

  defp registration({row, checked_at}, scope) do
    Map.merge(scope, %{
      policy: %{scope.policy | generation: row.generation, digest: row.digest},
      schema: row.schema_version,
      projection: row.projection,
      runtime_id: row.runtime_id,
      release_id: row.release_id,
      checked_at: checked_at,
      last_seen: row.last_seen_at,
      expires_at: row.expires_at
    })
  end
end
