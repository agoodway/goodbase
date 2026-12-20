defmodule GoodBase.CDC.Triggers.Backfill do
  @moduledoc "Explicit, bounded current-record scans for revision-keyed deterministic rules."
  import GoodBase.CDC
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.CDC.Triggers
  alias GoodBase.CDC.Triggers.{Rules, Service}

  @doc "Authorizes a scan for an already active grant."
  def start(scope, name) do
    Triggers.human(scope, "cdc:manage", fn account ->
      with r when is_list(r) <- Rules.rules()[name],
           [_ | _] <- r[:revision_key],
           true <- Rules.settings()[:mode] == :live,
           {:ok, _} <- Authorization.authorize(scope, r[:permission]),
           [[id, grant]] <-
             query(
               """
               INSERT INTO cdc_trigger_backfills(grant_id,membership,requester)
               SELECT g.id,$1::text::uuid,$2::text::uuid FROM cdc_trigger_grants g
               JOIN cdc_trigger_versions v USING(rule,version)
               WHERE account_id=$3::text::uuid AND rule=$4 AND stream=$5 AND digest=$6
               AND revoked_at IS NULL AND boundary IS NOT NULL
               AND gap=(SELECT coalesce(max(id),0) FROM cdc_gaps WHERE stream=$5)
               ON CONFLICT DO NOTHING RETURNING id::text,grant_id::text
               """,
               [
                 scope.account_user.id,
                 scope.user.id,
                 account,
                 name,
                 config()[:stream],
                 Rules.fingerprint(r)
               ]
             ).rows,
           {:ok, _} <- check_executor(id, grant, account, r) do
        Triggers.audit(scope, "backfill", id)
      else
        _ -> {:error, :not_allowed}
      end
    end)
  end

  @doc "Cancels the scan and any outstanding work, even after enumeration finished."
  def cancel(scope, id) do
    Triggers.human(scope, "cdc:manage", fn account ->
      case query(
             """
             UPDATE cdc_trigger_backfills b SET state='cancelled' FROM cdc_trigger_grants g
             WHERE g.id=b.grant_id AND g.account_id=$1::text::uuid AND b.id=$2::text::uuid AND b.state!='cancelled'
             """,
             [account, id]
           ).num_rows do
        1 ->
          query(
            "UPDATE cdc_trigger_intents SET state='cancelled',input=NULL WHERE backfill=$1::text::uuid AND state IN ('pending','dead')",
            [id]
          )

          Triggers.audit(scope, "cancel_backfill", id)

        0 ->
          {:error, :not_found}
      end
    end)
  end

  @doc "Returns the number of records examined and the enumeration state."
  def progress(scope, id) do
    Triggers.human(scope, "cdc:view", fn account ->
      case query(
             """
             SELECT b.state,b.processed FROM cdc_trigger_backfills b JOIN cdc_trigger_grants g ON g.id=b.grant_id
             WHERE g.account_id=$1::text::uuid AND b.id=$2::text::uuid
             """,
             [account, id]
           ).rows do
        [[state, count]] -> {:ok, %{state: state, processed: count}}
        _ -> {:error, :not_found}
      end
    end)
  end

  @doc "Checks the current backfill authorization for a locked intent."
  def allowed?(%{"backfill" => nil}, _), do: true

  def allowed?(row, r) do
    with [[member, user]] <-
           query(
             """
             SELECT membership::text,requester::text FROM cdc_trigger_backfills WHERE id=$1::text::uuid
             AND grant_id=$2::text::uuid AND state!='cancelled' AND expires>now() FOR SHARE
             """,
             [row["backfill"], row["grant_id"]]
           ).rows,
         {:ok, requester} <- Triggers.resolve(row["account_id"], member, user, "cdc:manage"),
         {:ok, _} <- Authorization.authorize(requester, r[:permission]) do
      true
    else
      _ -> false
    end
  end

  @doc false
  def poll do
    Repo.transaction(fn ->
      case query(
             """
             SELECT b.id::text,b.cursor_value,g.id::text,g.account_id::text,g.rule,
               v.digest,g.revoked_at IS NULL AND g.gap=(SELECT coalesce(max(id),0) FROM cdc_gaps WHERE stream=g.stream)
             FROM cdc_trigger_backfills b JOIN cdc_trigger_grants g ON g.id=b.grant_id JOIN cdc_trigger_versions v USING(rule,version)
             JOIN accounts a ON a.id=g.account_id WHERE b.state='scanning' AND b.due<=now() AND g.stream=$1
             ORDER BY b.due LIMIT 1 FOR SHARE OF a,g SKIP LOCKED FOR UPDATE OF b SKIP LOCKED
             """,
             [config()[:stream]]
           ).rows do
        [row] -> scan_locked(row)
        [] -> :idle
      end
    end)
  end

  defp scan_locked([id | _] = row), do: Service.preflight(id, fn -> scan(row) end)

  defp check_executor(id, grant, account, r),
    do: Service.preflight(id, fn -> executor(id, grant, account, r) end)

  defp executor(id, grant, account, r) do
    [[row]] =
      query(
        "SELECT to_jsonb(g) FROM cdc_trigger_grants g WHERE id=$1::text::uuid AND account_id=$2::text::uuid FOR SHARE",
        [grant, account]
      ).rows

    Triggers.executor(row, r, id)
  end

  defp scan([id, cursor, grant, account, name, hash, valid]) do
    row = %{"backfill" => id, "account_id" => account, "grant_id" => grant}

    with true <- valid,
         r when is_list(r) <- Rules.rules()[name],
         true <- Rules.fingerprint(r) == hash and allowed?(row, r),
         {:ok, scope} <- executor(id, grant, account, r) do
      query("SELECT pg_advisory_xact_lock(hashtext('cdc_trigger_capture'))")

      [[pending]] =
        query(
          "SELECT count(*) FROM cdc_trigger_intents WHERE account_id=$1::text::uuid AND state='pending'",
          [account]
        ).rows

      limit = min(50, Rules.limits()[:backlog] - pending)

      if limit > 0 do
        batch(scope, row, name, r, cursor, limit)
      else
        query(
          "UPDATE cdc_trigger_backfills SET due=now()+interval '5 seconds' WHERE id=$1::text::uuid",
          [id]
        )
      end
    else
      _ ->
        query("UPDATE cdc_trigger_backfills SET state='cancelled' WHERE id=$1::text::uuid", [id])
    end
  end

  defp batch(scope, row, name, r, cursor, limit) do
    {_, mod} = r[:target]
    {records, next} = mod.cdc_batch(scope, cursor, limit)

    true =
      length(records) <= limit and
        (is_nil(next) or (is_binary(next) and byte_size(next) <= 256 and next != cursor))

    for data <- records, do: add_record(data, r, mod, scope, row, name)

    query(
      """
      UPDATE cdc_trigger_backfills SET processed=processed+$2,cursor_value=$3,
        state=CASE WHEN $3::text IS NULL THEN 'done' ELSE 'scanning' END,due=now() WHERE id=$1::text::uuid
      """,
      [row["backfill"], length(records), next]
    )
  end

  defp add_record(data, r, mod, scope, row, name) do
    case Rules.project(r, data, %{}) do
      :skip ->
        :ok

      {:match, input} ->
        true = mod.cdc_authorized?(scope, input)
        serial = if r[:serialize_by], do: digest(input[r[:serialize_by]])

        query(
          """
          INSERT INTO cdc_trigger_intents(backfill,grant_id,account_id,rule,version,input,serial,occurred_at)
          VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,$4,$5,$6,$7,now())
          """,
          [row["backfill"], row["grant_id"], scope.account.id, name, r[:version], input, serial]
        )
    end
  end
end
