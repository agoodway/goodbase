defmodule GoodBase.Runtime.Production.Directory.Registration do
  @moduledoc "Tenant-specific directory predicates and the public projection of a live boot."

  alias GoodBase.Runtime.Production.{Fields, Policy}

  @ttl_ms 15_000

  @doc "The store applies all these predicates before limiting or fetching rows."
  @spec scope(Policy.pin(), binary()) :: map()
  def scope(pin, account_id) do
    %{
      deployment: pin.deployment,
      account_id: account_id,
      policy: pin,
      schema: "runtime.production.v1",
      projection: "prod-v1"
    }
  end

  @doc "Constructs only the authenticated local boot's registration."
  @spec build(map(), binary()) :: {:ok, map()} | {:error, atom()}
  def build(directory, account_id) do
    pin = directory.active.()
    now = directory.clock.()

    with {:ok, _} <- Policy.account(directory.policy, pin, account_id),
         true <- Fields.id?(directory.runtime_id, "ri_"),
         true <- Fields.label?(directory.release_id) and Fields.utc?(now) do
      {:ok,
       Map.merge(scope(pin, account_id), %{
         runtime_id: directory.runtime_id,
         release_id: directory.release_id,
         last_seen: now,
         expires_at: DateTime.add(now, @ttl_ms, :millisecond)
       })}
    else
      _ -> {:error, :forbidden}
    end
  end

  @doc "Checks even exact store hits, rejecting future, stale and incompatible rows."
  @spec check(term(), map(), DateTime.t()) :: :ok | {:error, atom()}
  def check(
        %{runtime_id: id, release_id: release, last_seen: seen, expires_at: expiry} = row,
        scope,
        now
      ) do
    cond do
      not same_tenant?(row, scope) ->
        {:error, :not_found}

      row[:policy] !== scope.policy ->
        {:error, :node_unavailable}

      not current?(seen, expiry, Map.get(row, :checked_at, now)) ->
        {:error, :node_unavailable}

      row[:projection] != scope.projection or row[:schema] != scope.schema ->
        {:error, :incompatible_version}

      Fields.id?(id, "ri_") and Fields.label?(release) ->
        :ok

      true ->
        {:error, :node_unavailable}
    end
  end

  def check(_, _, _), do: {:error, :node_unavailable}

  defp same_tenant?(row, scope),
    do: row[:deployment] == scope.deployment and row[:account_id] == scope.account_id

  defp current?(seen, expiry, now) do
    Fields.utc?(seen) and Fields.utc?(expiry) and Fields.utc?(now) and
      DateTime.diff(now, seen, :microsecond) in 0..(@ttl_ms * 1_000 - 1) and
      DateTime.before?(now, expiry)
  end

  @doc "Only public boot metadata crosses the discovery boundary."
  @spec project(map()) :: map()
  def project(row) do
    %{
      "runtime_id" => row.runtime_id,
      "release_id" => row.release_id,
      "last_seen" => DateTime.to_iso8601(row.last_seen)
    }
  end
end
