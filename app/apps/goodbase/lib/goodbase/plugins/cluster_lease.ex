defmodule GoodBase.Plugins.ClusterLease do
  @moduledoc "Installation-wide ownership. Contract changes reuse the same fence sequence."
  alias GoodBase.Plugins.Store
  alias GoodBase.Repo

  @doc "Claims only unowned or expired infrastructure using the database clock."
  def claim(plugin, key, contract) do
    owner = Ecto.UUID.generate()
    token = %{plugin_id: plugin, key: key, contract: contract, owner: owner}
    params = [plugin, key, contract, Ecto.UUID.dump!(owner)]

    transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '150ms'")

      result =
        Repo.query!(
          """
          INSERT INTO plugin_cluster_leases(plugin_id,runtime_key,contract_id,owner,fence,expires_at)
          VALUES ($1,$2,$3,$4,1,clock_timestamp()+interval '30 seconds')
          ON CONFLICT (plugin_id,runtime_key) DO NOTHING
          RETURNING fence
          """,
          params
        )

      case result.rows do
        [[fence]] -> {:ok, Map.put(token, :fence, fence)}
        [] -> takeover(params, token)
      end
    end)
  end

  defp takeover(params, token) do
    result =
      Repo.query!(
        """
        WITH expired AS (
          SELECT plugin_id,runtime_key FROM plugin_cluster_leases
          WHERE plugin_id=$1 AND runtime_key=$2 AND expires_at<=clock_timestamp()
          FOR UPDATE SKIP LOCKED
        )
        UPDATE plugin_cluster_leases l SET contract_id=$3,owner=$4,fence=l.fence+1,
          expires_at=clock_timestamp()+interval '30 seconds'
        FROM expired e WHERE l.plugin_id=e.plugin_id AND l.runtime_key=e.runtime_key
        RETURNING l.fence
        """,
        params
      )

    case result.rows do
      [[fence]] -> {:ok, Map.put(token, :fence, fence)}
      [] -> {:error, :busy}
    end
  end

  defp transaction(fun), do: Store.safe(fn -> Repo.transact(fun) end)

  @doc "Renews a live incarnation."
  def renew(token), do: update(token, 30, "FOR NO KEY UPDATE")
  @doc "Expires only this incarnation, retaining the high water mark."
  def release(token), do: update(token, 0, "FOR UPDATE")

  defp update(token, seconds, lock_mode) do
    Store.safe(fn ->
      result =
        Repo.query!(
          """
          WITH locked AS (
            SELECT plugin_id,runtime_key FROM plugin_cluster_leases
            WHERE plugin_id=$1 AND runtime_key=$2 AND contract_id=$3 AND owner=$4 AND fence=$5
            #{lock_mode}
          )
          UPDATE plugin_cluster_leases l SET expires_at=clock_timestamp()+$6::integer*interval '1 second'
          FROM locked WHERE l.plugin_id=locked.plugin_id AND l.runtime_key=locked.runtime_key
            AND l.expires_at>clock_timestamp()
          """,
          params(token) ++ [seconds]
        )

      if result.num_rows == 1, do: {:ok, :updated}, else: {:error, :stale_binding}
    end)
  end

  @doc "Holds ownership through commit."
  def write(token, fun),
    do: transaction(fn -> with :ok <- verify(token), do: fun.() end)

  @doc "Locks the row before sampling expiry inside the caller's transaction."
  def verify(token) do
    result =
      Repo.query!(
        """
        SELECT expires_at > clock_timestamp() FROM (
          SELECT expires_at FROM plugin_cluster_leases
          WHERE plugin_id=$1 AND runtime_key=$2 AND contract_id=$3 AND owner=$4 AND fence=$5
          FOR KEY SHARE
        ) AS locked
        """,
        params(token)
      )

    if result.rows == [[true]], do: :ok, else: {:error, :stale_binding}
  end

  defp params(t), do: [t.plugin_id, t.key, t.contract, Ecto.UUID.dump!(t.owner), t.fence]
end
