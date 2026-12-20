defmodule GoodBase.Plugins.Lease do
  @moduledoc false
  alias GoodBase.Plugins.{Activation, Runtime, Store}
  alias GoodBase.Repo

  @doc "Claims an absent or expired lease after checking the approved worker key."
  def claim(ref, key) when is_binary(key), do: claim(ref, key, key)

  def claim_runtime(ref, row), do: claim(ref, "runtime:" <> row.key, row)

  defp claim(ref, key, operation) do
    locked(:claim, ref, operation, fn row ->
      owner = Ecto.UUID.generate()
      params = [uuid(row.id), key, uuid(ref.generation), uuid(owner)]

      result =
        Repo.query!(
          """
            INSERT INTO plugin_worker_leases(binding_id,worker_key,generation,owner,fence,expires_at)
            VALUES ($1,$2,$3,$4,1,timezone('UTC',clock_timestamp())+interval '30 seconds')
            ON CONFLICT (binding_id,worker_key) DO NOTHING
            RETURNING fence
          """,
          params
        )

      result =
        case result.rows do
          [[fence]] -> {:ok, %{ref: ref, key: key, owner: owner, fence: fence}}
          [] -> takeover(params, ref, key, owner)
        end

      with {:ok, token} <- result, do: {:ok, Map.put(token, :operation, operation)}
    end)
  end

  defp takeover(params, ref, key, owner) do
    result =
      Repo.query!(
        """
          WITH expired AS (
            SELECT binding_id,worker_key FROM plugin_worker_leases
            WHERE binding_id=$1 AND worker_key=$2 AND expires_at<=timezone('UTC',clock_timestamp())
            FOR UPDATE SKIP LOCKED
          )
          UPDATE plugin_worker_leases l SET generation=$3,owner=$4,fence=l.fence+1,
            expires_at=timezone('UTC',clock_timestamp())+interval '30 seconds'
          FROM expired e WHERE l.binding_id=e.binding_id AND l.worker_key=e.worker_key
          RETURNING l.fence
        """,
        params
      )

    case result.rows do
      [[fence]] -> {:ok, %{ref: ref, key: key, owner: owner, fence: fence}}
      [] -> {:error, :busy}
    end
  end

  @doc "Returns seconds until expiry according to the database clock."
  def retry_after(ref, key) do
    result =
      Store.safe(fn ->
        Repo.query!(
          """
          SELECT ceil(extract(epoch FROM (l.expires_at-timezone('UTC',clock_timestamp()))))::integer
          FROM plugin_worker_leases l JOIN plugin_bindings b ON l.binding_id=b.id
          WHERE b.account_id=$1 AND b.plugin_id=$2 AND l.worker_key=$3 AND l.generation=$4
          """,
          [uuid(ref.account_id), ref.plugin_id, key, uuid(ref.generation)]
        )
      end)

    case result do
      %{rows: [[seconds]]} -> max(1, min(30, seconds))
      _ -> 5
    end
  end

  defp locked(operation, ref, key, fun) do
    Store.safe(fn -> transaction(operation, ref, key, fun) end)
  end

  defp approved?(entry, _, key) when is_binary(key), do: Map.has_key?(entry.workers, key)

  defp approved?(_, ref, row), do: selected_runtime?(ref, row)

  defp selected_runtime?(ref, row) do
    catalog = GoodBase.Plugins.catalog()

    with %{registrations: rows} <- catalog.by_id[ref.plugin_id],
         %{scope: :account} <- row.options,
         {:ok, policy} <- Map.fetch(catalog.lifecycle, {ref.plugin_id, row.key}) do
      row.kind == :runtime and row in rows and Runtime.selected?(catalog, policy)
    else
      _ -> false
    end
  end

  defp transaction(operation, ref, key, fun) do
    capability = if is_binary(key), do: key, else: key.capability
    limit_wait = operation == :claim and not Repo.in_transaction?()

    Repo.transact(fn ->
      if limit_wait, do: Repo.query!("SET LOCAL lock_timeout = '150ms'")

      with {:ok, {row, entry}} <- Activation.check(ref, capability),
           true <- approved?(entry, ref, key) do
        fun.(row)
      else
        false -> {:error, :stale_binding}
        error -> error
      end
    end)
  end

  @doc "Extends ownership only while the captured fence and binding remain valid."
  def renew(token) do
    locked(:renew, token.ref, token.operation, fn _ ->
      with :ok <- verify(token), do: update(token, true)
    end)
  end

  @doc "Expires the matching incarnation without deleting its fence history."
  def release(token), do: Store.safe(fn -> Repo.transact(fn -> release_locked(token) end) end)

  defp release_locked(token) do
    result =
      Repo.query!(
        """
          SELECT 1 FROM plugin_worker_leases l JOIN plugin_bindings b ON b.id=l.binding_id
          WHERE b.account_id=$1 AND b.plugin_id=$2 AND l.worker_key=$3 AND l.owner=$4
          AND l.fence=$5 FOR UPDATE OF l
        """,
        params(token)
      )

    if result.num_rows == 1, do: update(token, false), else: {:error, :stale_binding}
  end

  defp update(token, renew) do
    result =
      Repo.query!(
        """
        UPDATE plugin_worker_leases l SET expires_at=timezone('UTC',clock_timestamp())+$6::integer*interval '1 second'
        FROM plugin_bindings b WHERE b.id=l.binding_id AND b.account_id=$1 AND b.plugin_id=$2
        AND l.worker_key=$3 AND l.owner=$4 AND l.fence=$5 AND l.generation=$7 AND b.generation=$7
        AND l.expires_at>timezone('UTC',clock_timestamp())
        """,
        params(token) ++ [if(renew, do: 30, else: 0), uuid(token.ref.generation)]
      )

    if result.num_rows == 1, do: {:ok, :updated}, else: {:error, :stale_binding}
  end

  @doc "Locks the current lease for one write or admission. Non-worker calls have no lease."
  def verify(nil), do: :ok

  def verify(%{operation: %{kind: :runtime} = row, ref: ref} = token) do
    if selected_runtime?(ref, row), do: verify_fence(token), else: {:error, :stale_binding}
  end

  def verify(token), do: verify_fence(token)

  defp verify_fence(token) do
    result =
      Repo.query!(
        """
        SELECT l.expires_at FROM plugin_worker_leases l JOIN plugin_bindings b ON b.id=l.binding_id
        WHERE b.account_id=$1 AND b.plugin_id=$2 AND l.worker_key=$3 AND l.owner=$4
        AND l.fence=$5 AND l.generation=$6 AND b.generation=$6 AND b.enabled
        FOR KEY SHARE OF l
        """,
        params(token) ++ [uuid(token.ref.generation)]
      )

    case result.rows do
      [[expires_at]] -> check_expiry(expires_at)
      [] -> {:error, :stale_binding}
    end
  end

  defp check_expiry(expires_at) do
    case Repo.query!("SELECT $1::timestamp > timezone('UTC',clock_timestamp())", [expires_at]).rows do
      [[true]] -> :ok
      [[false]] -> {:error, :stale_binding}
    end
  end

  @doc "Advances all worker fences under the binding mutation lock."
  def revoke(row) do
    Repo.query!(
      """
      UPDATE plugin_worker_leases l SET expires_at=timezone('UTC',clock_timestamp()),fence=fence+1
      FROM plugin_bindings b WHERE b.id=l.binding_id AND b.account_id=$1 AND b.plugin_id=$2
      """,
      [uuid(row.account_id), row.plugin_id]
    )
  end

  @doc "Fences workers for a batch of retired bindings."
  def revoke_bindings([]), do: :ok

  def revoke_bindings(ids) do
    Repo.query!(
      """
      UPDATE plugin_worker_leases SET expires_at=timezone('UTC',clock_timestamp()),fence=fence+1
      WHERE binding_id = ANY($1::uuid[])
      """,
      [Enum.map(ids, &uuid/1)]
    )
  end

  defp params(t), do: [uuid(t.ref.account_id), t.ref.plugin_id, t.key, uuid(t.owner), t.fence]
  defp uuid(id), do: Ecto.UUID.dump!(id)
end
