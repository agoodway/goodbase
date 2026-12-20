defmodule GoodBase.CDC.Recovery do
  @moduledoc "Account-scoped failed work and installation-only gap accounting. Never modifies replication slots."
  import GoodBase.CDC
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Authorization, Repo}

  @doc "Lists up to 100 quarantined items after the supplied work ID."
  def failed(scope, after_id \\ 0) do
    access(scope, "cdc:view", fn account ->
      query(
        """
        SELECT id,stream,lsn::text,ordinal,destination,attempts,failure FROM cdc_work
        WHERE state='quarantined' AND account_id=$1::text::uuid AND id>$2 ORDER BY id LIMIT 100
        """,
        [account, after_id]
      ).rows
    end)
  end

  @doc "Requeues one failed item with its original projection."
  def replay(scope, id, reason) do
    access(scope, "cdc:replay", fn account ->
      update =
        query(
          """
          UPDATE cdc_work SET state='pending',attempts=0,due=now(),failure=NULL
          WHERE id=$1 AND account_id=$2::text::uuid AND state='quarantined'
          """,
          [id, account]
        )

      record(scope, "replay", %{work: id, account: account}, reason, update)
    end)
  end

  @doc "Permanently releases a quarantined item and its ordering key."
  def discard(scope, id, reason, confirmation) do
    manage(scope, confirmation, fn ->
      update =
        query(
          "UPDATE cdc_work SET state='discarded',finished_at=now() WHERE id=$1 AND state='quarantined'",
          [id]
        )

      record(scope, "discard", %{work: id}, reason, update)
    end)
  end

  @doc "Lists open gaps and route outcomes for installation administrators."
  def gaps(scope) do
    admin(scope, fn ->
      query("""
      SELECT g.id,g.stream,g.first_missing::text,g.last_missing::text,r.destination,r.relation,r.operation,r.strategy,r.outcome
      FROM cdc_gaps g JOIN cdc_recovery r ON g.id=r.gap WHERE g.closed_at IS NULL ORDER BY g.id
      """).rows
    end)
  end

  @doc "Records a gap and snapshots recovery obligations for all configured routes."
  def open(scope, first, last, reason, confirmation) do
    manage(scope, confirmation, fn ->
      opts = config()

      [[id]] =
        query(
          "INSERT INTO cdc_gaps(stream,first_missing,last_missing) VALUES ($1,$2::text::pg_lsn,$3::text::pg_lsn) RETURNING id",
          [opts[:stream], first, last]
        ).rows

      for {table, spec} <- opts[:tables],
          {op, rule} <- spec[:operations],
          {key, _} <- rule[:routes] do
        query(
          "INSERT INTO cdc_recovery(gap,destination,relation,operation,strategy) VALUES ($1,$2,$3,$4,$5)",
          [
            id,
            to_string(key),
            table,
            to_string(op),
            to_string(opts[:destinations][key].recovery())
          ]
        )
      end

      audit(scope, "open", %{gap: id}, reason, "opened")
      id
    end)
  end

  @doc "Records a single route outcome without executing external actions."
  def resolve(scope, {id, dest, table, op}, outcome, reason, confirmation)
      when outcome in [:reconciled, :loss_accepted] do
    manage(scope, confirmation, fn ->
      update =
        query(
          """
          UPDATE cdc_recovery SET outcome=$5 WHERE gap=$1 AND destination=$2 AND relation=$3 AND operation=$4 AND outcome IS NULL
          """,
          [id, dest, table, op, to_string(outcome)]
        )

      record(
        scope,
        to_string(outcome),
        %{gap: id, destination: dest, table: table, operation: op},
        reason,
        update
      )
    end)
  end

  @doc "Closes a gap once all obligations are resolved."
  def close(scope, id, reason, confirmation) do
    manage(scope, confirmation, fn ->
      update =
        query(
          """
          UPDATE cdc_gaps SET closed_at=now() WHERE id=$1 AND closed_at IS NULL
          AND NOT EXISTS(SELECT FROM cdc_recovery WHERE gap=$1 AND outcome IS NULL)
          """,
          [id]
        )

      record(scope, "close", %{gap: id}, reason, update)
    end)
  end

  defp record(scope, action, target, reason, update) do
    outcome = if update.num_rows == 1, do: :ok, else: :unavailable
    audit(scope, action, target, reason, to_string(outcome))
    outcome
  end

  defp audit(scope, action, target, reason, outcome) do
    true = is_binary(reason) and Regex.match?(~r/\A[a-zA-Z0-9_.-]{1,80}\z/, reason)

    query(
      "INSERT INTO cdc_audit(actor,action,target,reason,outcome) VALUES ($1::text::uuid,$2,$3,$4,$5)",
      [scope.user.id, action, target, reason, outcome]
    )
  end

  defp access(
         %Scope{account: %{id: id}, impersonator: nil, admin_api_key: nil} = scope,
         permission,
         fun
       ) do
    cond do
      Scope.superadmin?(scope) ->
        admin(scope, fn -> fun.(id) end)

      GoodBase.CDC.Permissions in Authorization.Catalog.features() ->
        Authorization.permission_transaction(scope, permission, fn _ -> {:ok, fun.(id)} end)

      true ->
        {:error, :unauthorized}
    end
  end

  defp access(_, _, _), do: {:error, :unauthorized}

  defp manage(scope, :confirm, fun), do: admin(scope, fun)
  defp manage(_, _, _), do: {:error, :confirmation_required}

  defp admin(%Scope{admin_api_key: nil} = scope, fun) do
    Repo.transaction(fn ->
      unless Scope.superadmin?(scope) and
               query("SELECT 1 FROM users WHERE id=$1::text::uuid AND superadmin FOR SHARE", [
                 scope.user.id
               ]).num_rows == 1,
             do: Repo.rollback(:unauthorized)

      fun.()
    end)
  end

  defp admin(_, _), do: {:error, :unauthorized}
end
