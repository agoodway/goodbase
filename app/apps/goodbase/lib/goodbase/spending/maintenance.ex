defmodule GoodBase.Spending.Maintenance do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.{Audit, Repo}
  alias GoodBase.Spending.{Access, AlertSink, Call, Execution, Gate, Ledger, Settlement}

  @doc "Leases one due lookup and compares the revision on settlement."
  def reconcile do
    with {:ok, %Call{} = call} <- Repo.transact(&lease_call/0) do
      op = Gate.registered(Repo.get!(Execution, call.execution_id).operation)
      result = lookup(op, call)

      case result do
        {:confirmed, _, _, _} -> reconcile_result(call, result)
        {:unbilled, _} -> reconcile_result(call, result)
        _ -> {:ok, :pending}
      end
    end
  end

  defp reconcile_result(call, result) do
    case Settlement.finalize(call, result) do
      {:ok, {%Call{state: state}, _}} when state in ["confirmed", "unbilled"] -> {:ok, :settled}
      {:ok, _} -> {:ok, :pending}
      error -> error
    end
  end

  defp lease_call do
    Ledger.lock()
    now = Ledger.now()

    query =
      from c in Call,
        where: c.state == "uncertain" and c.due_at <= ^now,
        order_by: c.due_at,
        limit: 1,
        lock: "FOR UPDATE SKIP LOCKED"

    case Repo.one(query) do
      nil ->
        {:ok, :idle}

      call ->
        age = DateTime.diff(now, call.inserted_at)
        if age >= 86_400, do: Ledger.alert("overdue/" <> call.id)
        delay = min(3600, 60 + div(age, 2) + :rand.uniform(60))
        {:ok, Repo.update!(Ecto.Changeset.change(call, due_at: DateTime.add(now, delay)))}
    end
  end

  defp lookup(nil, _), do: :unknown

  defp lookup(op, call) do
    if op.project == call.quote["project"] and op.provider == call.quote["provider"] and
         op.sku == call.quote["sku"] and Code.ensure_loaded?(op.adapter) and
         function_exported?(op.adapter, :lookup, 1) do
      op.adapter.lookup(call.id)
    else
      :unknown
    end
  end

  @doc "Leases one alert for delivery outside database locks."
  def deliver do
    sink = AlertSink.operator()

    with {:ok, {key, attempt}} <- Repo.transact(fn -> lease_alert(not is_nil(sink)) end),
         :ok <- AlertSink.deliver(key, sink) do
      Repo.query!("UPDATE spending_alerts SET due_at=NULL WHERE key=$1 AND attempts=$2", [
        key,
        attempt
      ])

      {:ok, :delivered}
    end
  end

  defp lease_alert(operator?) do
    %{rows: rows} =
      Repo.query!(
        """
        UPDATE spending_alerts SET attempts=attempts+1,
        due_at=clock_timestamp()+interval '1 minute' * power(2, attempts)
        WHERE key=(SELECT key FROM spending_alerts WHERE due_at<=clock_timestamp()
        AND attempts<8 AND ($1 OR key LIKE 'month/%/financial/%/money/%')
        ORDER BY due_at LIMIT 1 FOR UPDATE SKIP LOCKED)
        RETURNING key, attempts
        """,
        [operator?]
      )

    case rows do
      [] -> {:ok, :idle}
      [[key, n]] -> {:ok, {key, n}}
    end
  end

  @doc "Replays the journal under lock and stops admission on drift."
  def verify(actor, repair?, reason) do
    Access.admin(actor, fn ->
      unless Access.label?(reason) and is_boolean(repair?), do: Repo.rollback(:invalid)
      global = Ledger.lock()

      case compare_balances() do
        :balanced ->
          {:ok, :balanced}

        {:drift, expected} ->
          drift(actor, global, expected, repair?, reason)
      end
    end)
  end

  @doc "Read-only journal replay. The caller must hold the installation ledger lock."
  @spec balanced?() :: boolean()
  def balanced?, do: compare_balances() == :balanced

  defp compare_balances do
    expected = journal_totals()
    actual = Map.new(Repo.all(from b in "spending_buckets", select: {b.key, b.exposure}))
    if expected == actual, do: :balanced, else: {:drift, expected}
  end

  defp drift(actor, global, expected, repair?, reason) do
    details = %{actor: actor.user.id, reason: reason, repair: repair?}
    next = Access.save(global, %{paused: true}, details)
    Ledger.alert("drift/#{next.revision}")
    if repair?, do: rebuild(expected)

    Audit.log(actor, "spending.drift", {"spending", "installation"},
      metadata: %{"reason" => reason, "repair" => repair?}
    )

    {:ok, {:paused, next.revision}}
  end

  defp journal_totals do
    %{rows: rows} =
      Repo.query!("""
      WITH entries AS (
        SELECT
          bucket_key,
          COALESCE(details->'after', '{}'::jsonb) AS after_map,
          COALESCE(details->'before', '{}'::jsonb) AS before_map
        FROM spending_journal,
             LATERAL jsonb_array_elements_text(COALESCE(details->'buckets', '[]'::jsonb)) AS bucket_key
        WHERE event != 'control'
      ),
      deltas AS (
        SELECT
          e.bucket_key,
          u.unit,
          SUM(u.delta)::bigint AS total
        FROM entries e
        LEFT JOIN LATERAL (
          SELECT key AS unit, value::bigint AS delta FROM jsonb_each_text(e.after_map)
          UNION ALL
          SELECT key AS unit, -(value::bigint) AS delta FROM jsonb_each_text(e.before_map)
        ) u ON true
        GROUP BY e.bucket_key, u.unit
      )
      SELECT
        bucket_key,
        COALESCE(
          jsonb_object_agg(unit, total) FILTER (WHERE unit IS NOT NULL),
          '{}'::jsonb
        ) AS exposure
      FROM deltas
      GROUP BY bucket_key
      """)

    Map.new(rows, fn [key, exposure] -> {key, exposure} end)
  end

  defp rebuild(expected) do
    Repo.delete_all("spending_buckets")

    Enum.each(expected, fn {key, exposure} ->
      if Enum.any?(Map.values(exposure), &(&1 < 0)), do: Repo.rollback(:invalid)
      Repo.insert_all("spending_buckets", [%{key: key, exposure: exposure}])
    end)
  end
end
