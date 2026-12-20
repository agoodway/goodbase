defmodule GoodBase.CDC.Triggers.Dispatch do
  @moduledoc "Database-coordinated admission and settlement for deterministic PgFlow workers."
  use GenServer
  import GoodBase.CDC
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.CDC.Triggers
  alias GoodBase.CDC.Triggers.{ActionJob, Backfill, Evidence, Rules, Service}
  require Logger

  @doc "Builds the optional trigger poller child list."
  def children(opts) do
    if opts[:destinations][:triggers] == Triggers do
      if Rules.settings()[:mode] == :live and not available?(),
        do:
          Logger.error(
            "CDC trigger admission requires registered PgFlow workers sharing the GoodBase.Repo transaction"
          )

      [__MODULE__]
    else
      []
    end
  end

  defp available? do
    opts = GoodBase.PgFlow.runtime_opts()
    repo = :persistent_term.get({PgFlow, :repo}, nil) || Application.get_env(:pgflow, :repo)

    repo == Repo and opts[:repo] == Repo and
      Enum.all?(Rules.rules(), fn {_, r} ->
        {kind, mod} = Rules.worker(r)
        mod in opts[if(kind == :job, do: :jobs, else: :flows)]
      end)
  end

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  @impl true
  def init(nil), do: {:ok, nil, 0}
  @impl true
  def handle_info(:timeout, nil) do
    reconcile()

    query("""
    UPDATE cdc_trigger_intents SET input=NULL WHERE id IN (
      SELECT id FROM cdc_trigger_intents WHERE occurred_at<now()-interval '24 hours'
      AND input IS NOT NULL AND state NOT IN ('pending','running','investigate') LIMIT 500 FOR UPDATE SKIP LOCKED)
    """)

    once()
    if live?() and Rules.settings()[:paused] != true, do: Backfill.poll()
    {:noreply, nil, 500}
  rescue
    _ ->
      Logger.error("CDC trigger poll failed")
      {:noreply, nil, 5000}
  end

  @doc "Attempts one due intent from each of up to 16 accounts."
  def once do
    if live?() and Rules.settings()[:paused] != true do
      for [id, account, n] <-
            query("""
            SELECT id::text,account_id::text,failures FROM (
              SELECT DISTINCT ON(account_id) * FROM cdc_trigger_intents
              WHERE state='pending' AND due<=now() ORDER BY account_id,due,id
            ) candidates ORDER BY due,id LIMIT 16
            """).rows,
          do: admit(id, account, n)
    else
      :disabled
    end
  end

  @doc "Checks the live dispatcher and its same-Repo worker registrations."
  def live?,
    do:
      config()[:enabled] == true and config()[:destinations][:triggers] == Triggers and
        Rules.settings()[:enabled] == true and Rules.settings()[:mode] == :live and available?()

  defp admit(id, account, n) do
    Repo.transaction(fn ->
      lock_account(account)

      case locked(id, account, "pending") do
        nil ->
          :busy

        row ->
          preflight(row, id)
      end
    end)
  rescue
    _ ->
      delay = min(300, 5 * Integer.pow(2, min(n, 6))) * (0.8 + :rand.uniform() * 0.2)

      query(
        """
        UPDATE cdc_trigger_intents SET failures=failures+1,due=now()+$3::float8*interval '1 second',
        state=CASE WHEN failures>=7 THEN 'dead' ELSE 'pending' END
        WHERE id=$1::text::uuid AND state='pending' AND failures=$2 AND due<=now()
        """,
        [id, n, delay]
      )

      signal(:trigger_failure, %{count: 1})
      :failed
  end

  defp preflight(row, id), do: Service.preflight(id, fn -> admit_locked(row, id) end)

  defp admit_locked(row, id) do
    case authorize(row) do
      {:ok, scope, r} ->
        schedule(row, scope, r)

      :blocked ->
        signal(:trigger_blocked, %{count: 1})
        defer(id, 60)

      :denied ->
        denied(row)
        finish(id, "cancelled")
    end
  end

  defp lock_account(account),
    do: query("SELECT id FROM accounts WHERE id=$1::text::uuid FOR SHARE", [account])

  @doc "Locks one account-scoped intent in the expected state."
  def locked(id, account, state) do
    case query(
           """
           SELECT to_jsonb(i)||jsonb_build_object('service_account_id',g.service_account_id,'service_generation',g.service_generation,
             'execution_id',(SELECT e.id FROM cdc_trigger_executions e WHERE e.intent=i.id AND e.attempt=i.attempt AND i.state='running'),
             'membership',g.membership,'executor',g.executor,'stream',g.stream,
             'valid',g.revoked_at IS NULL AND g.boundary IS NOT NULL AND i.occurred_at>now()-interval '24 hours',
             'continuous',g.gap=(SELECT coalesce(max(id),0) FROM cdc_gaps WHERE stream=g.stream),
             'slot_ok',EXISTS(SELECT FROM pg_replication_slots p JOIN cdc_streams s ON s.source->>'slot'=p.slot_name
               WHERE s.stream=g.stream AND p.database=current_database() AND p.plugin='pgoutput'
               AND p.wal_status IN ('reserved','extended') AND NOT p.temporary)),v.digest
           FROM cdc_trigger_intents i JOIN cdc_trigger_grants g ON g.id=i.grant_id AND g.account_id=i.account_id
             AND g.rule=i.rule AND g.version=i.version JOIN cdc_trigger_versions v ON v.rule=g.rule AND v.version=g.version
           WHERE i.id=$1::text::uuid AND i.account_id=$2::text::uuid AND i.state=$3 AND ($3!='pending' OR i.due<=now())
           #{intent_locks(state)}
           """,
           [id, account, state]
         ).rows do
      [[row, hash]] -> Map.put(row, "hash", hash)
      [] -> nil
    end
  end

  defp intent_locks("running"), do: "FOR UPDATE OF i FOR SHARE OF g"
  defp intent_locks(_), do: "FOR UPDATE OF i SKIP LOCKED FOR SHARE OF g SKIP LOCKED"

  @doc "Checks the pinned rule and live delegation for a locked intent."
  def authorize(%{"state" => "dead"} = row),
    do: Service.preflight(row["id"], fn -> check(row) end)

  def authorize(row), do: check(row)

  defp check(row) do
    r = Rules.rules()[row["rule"]]

    cond do
      not row["valid"] or not row["continuous"] or row["stream"] != config()[:stream] ->
        :denied

      not row["slot_ok"] or is_nil(r) or Rules.fingerprint(r) != row["hash"] ->
        :blocked

      true ->
        {_, mod} = r[:target]

        with {:ok, scope} <-
               Triggers.executor(row, r, row["execution_id"] || row["id"]),
             true <- Backfill.allowed?(row, r),
             true <- Rules.input?(mod, row["input"]),
             true <- mod.cdc_authorized?(scope, row["input"]) do
          {:ok, scope, r}
        else
          _ -> :denied
        end
    end
  end

  defp schedule(row, scope, r) do
    query("SELECT pg_advisory_xact_lock(hashtext('cdc_trigger_slots'))")

    if capacity?(row) and allow_start?(row["rule"]) do
      {:ok, run} =
        Authorization.permission_transaction(scope, r[:permission], fn _ ->
          id = Ecto.UUID.generate()
          input = %{"execution_id" => id}

          {_, mod} = Rules.worker(r)
          expected = length(mod.__pgflow_definition__().steps)
          {:ok, run} = enqueue(Rules.worker(r), input)

          query(
            """
            INSERT INTO cdc_trigger_executions(id,intent,attempt,run_id,expected_steps)
            VALUES ($1::text::uuid,$2::text::uuid,$3,$4::text::uuid,$5)
            """,
            [id, row["id"], row["attempt"] + 1, run, expected]
          )

          query(
            "UPDATE cdc_trigger_intents SET state='running',attempt=attempt+1 WHERE id=$1::text::uuid",
            [row["id"]]
          )

          Evidence.worker(scope, Map.put(row, "execution_id", id), "admitted", %{run_id: run})
          {:ok, run}
        end)

      run
    else
      defer(row["id"], 5)
    end
  end

  defp enqueue({:job, mod}, input), do: PgFlow.enqueue(mod, input)
  defp enqueue({:flow, mod}, input), do: PgFlow.start_flow(mod, input)

  defp capacity?(row) do
    l = Rules.limits()

    [[ok]] =
      query(
        """
        SELECT count(*)<$2 AND count(*) FILTER(WHERE a.account_id=c.account_id)<$3
          AND count(*) FILTER(WHERE a.rule=c.rule)<$4
          AND count(*) FILTER(WHERE a.account_id=c.account_id AND a.rule=c.rule AND a.serial=c.serial)=0
        FROM (SELECT * FROM cdc_trigger_intents WHERE state IN ('running','investigate')) a
        CROSS JOIN (SELECT account_id,rule,serial FROM cdc_trigger_intents WHERE id=$1::text::uuid) c
        """,
        [row["id"], l[:active], l[:active_per_account], l[:active_per_rule]]
      ).rows

    ok
  end

  defp allow_start?(rule) do
    [[ok]] =
      query(
        """
        INSERT INTO cdc_trigger_breakers AS b(rule) VALUES ($1)
        ON CONFLICT(rule) DO UPDATE SET
          starts=CASE WHEN b.window_start<now()-interval '1 minute' THEN 1 ELSE b.starts+1 END,
          window_start=greatest(b.window_start,CASE WHEN b.window_start<now()-interval '1 minute' THEN now() END),
          paused=b.paused OR (b.window_start>=now()-interval '1 minute' AND b.starts>=$2)
        RETURNING NOT paused
        """,
        [rule, Rules.limits()[:starts_per_minute]]
      ).rows

    if not ok, do: signal(:trigger_paused, %{count: 1}, %{rule: rule})
    ok
  end

  defp defer(id, seconds),
    do:
      query(
        "UPDATE cdc_trigger_intents SET due=now()+$2::int*interval '1 second' WHERE id=$1::text::uuid",
        [id, seconds]
      )

  defp finish(id, state) do
    query("UPDATE cdc_trigger_intents SET state=$2 WHERE id=$1::text::uuid", [id, state])
    signal(:trigger_settled, %{count: 1}, %{state: state})
  end

  @doc "Runs one registered local step under fresh authority with a transactional receipt."
  def step(mod, ctx), do: execute_step(mod, ctx, :initial)

  defp execute_step(mod, %PgFlow.Context{repo: Repo, run_id: run, step_slug: slug} = ctx, phase) do
    %{"execution_id" => id} = PgFlow.Context.get_flow_input(ctx)

    {:ok, result} =
      Repo.transaction(fn ->
        case query(
               """
               SELECT i.id::text,i.account_id::text FROM cdc_trigger_executions e
               JOIN cdc_trigger_intents i ON i.id=e.intent AND i.attempt=e.attempt
               JOIN pgflow.runs p ON p.run_id=e.run_id AND p.status='started'
               JOIN pgflow.step_tasks t ON t.run_id=p.run_id AND t.status='started'
                 AND t.step_slug=$4 AND t.task_index=$5 AND t.attempts_count=$6
               WHERE e.id=$1::text::uuid AND e.run_id=$2::text::uuid AND e.outcome IS NULL AND i.state='running'
                 AND p.flow_slug=$3 AND p.input=jsonb_build_object('execution_id',$1::text)
               FOR SHARE OF t
               """,
               [
                 id,
                 run,
                 to_string(mod.__pgflow_slug__()),
                 to_string(slug),
                 ctx.task_index,
                 ctx.attempt
               ]
             ).rows do
          [[intent, account]] ->
            run_step(account, intent, mod, slug, id, phase)

          [] ->
            :unbound
        end
      end)

    case result do
      {:dispatch, send_once} -> execute_step(mod, ctx, {:settled, send_once.()})
      _ -> %{}
    end
  rescue
    _ -> reraise RuntimeError, [message: "CDC step failed"], []
  catch
    _, _ -> reraise RuntimeError, [message: "CDC step failed"], []
  end

  defp run_step(account, intent, mod, slug, id, phase) do
    lock_account(account)
    row = locked(intent, account, "running") || raise "busy"

    case query(
           "SELECT outcome FROM cdc_trigger_executions WHERE id=$1::text::uuid AND attempt=$2 FOR UPDATE",
           [id, row["attempt"]]
         ).rows do
      [[nil]] -> authorized_step(row, mod, slug, id, phase)
      _ -> :unbound
    end
  end

  defp authorized_step(_, ActionJob, _, id, {:settled, :investigate}),
    do: outcome(id, "investigate")

  defp authorized_step(row, mod, slug, id, phase) do
    with true <- live?(),
         {:ok, scope, r} <- authorize(row),
         {_, ^mod} <- Rules.worker(r),
         %{slug: step} <-
           Enum.find(
             mod.__pgflow_definition__().steps,
             &(to_string(&1.slug) == to_string(slug))
           ) do
      effect(scope, r, mod, step, row, {id, phase})
    else
      _ ->
        denied(row)
        outcome(id, if(match?({:settled, {:ok, _}}, phase), do: "investigate", else: "denied"))
    end
  end

  defp effect(scope, r, mod, step, row, {id, phase}) do
    {:ok, result} =
      Authorization.permission_transaction(scope, r[:permission], fn _ ->
        identity =
          if r[:revision_key],
            do: {row["account_id"], row["rule"], Map.take(row["input"], r[:revision_key])},
            else: row["id"]

        key = digest({identity, step})
        query("SELECT pg_advisory_xact_lock(hashtext($1))", [Base.encode16(key)])

        {:ok, apply_once(mod, step, scope, row, key, {id, phase})}
      end)

    result
  end

  defp apply_once(mod, step, scope, row, key, {id, phase}) do
    intent = row["id"]

    case query("SELECT intent::text FROM cdc_trigger_effects WHERE effect_key=$1", [key]).rows do
      [] ->
        perform_once(mod, step, scope, row, key, {id, phase})

      [[^intent]] ->
        :ok

      [[_]] ->
        query(
          "INSERT INTO cdc_trigger_duplicates VALUES ($1::text::uuid,$2) ON CONFLICT DO NOTHING",
          [intent, to_string(step)]
        )
    end
  end

  defp invoke(ActionJob, _, scope, row, key, {id, phase}),
    do: ActionJob.perform_action(scope, row, id, key, phase)

  defp invoke(mod, step, scope, row, key, _),
    do: mod.cdc_perform(step, scope, row["input"], key)

  defp perform_once(mod, step, scope, row, key, {id, phase}) do
    case invoke(mod, step, scope, row, Base.encode16(key), {id, phase}) do
      {:dispatch, fun} when mod == ActionJob ->
        {:dispatch, fun}

      status when status in [:investigate, :budget_exhausted] and mod == ActionJob ->
        outcome(id, Atom.to_string(status))

      :ok ->
        Evidence.worker(scope, row, "effect", %{
          step: to_string(step),
          effect_key: Base.encode16(key)
        })

        query("INSERT INTO cdc_trigger_effects VALUES ($1::text::uuid,$2,$3)", [
          row["id"],
          to_string(step),
          key
        ])

      status when status in [:denied, :stale] ->
        outcome(id, Atom.to_string(status))

      _ ->
        raise "retry"
    end
  end

  defp denied(row) do
    if query("SELECT 1 FROM accounts WHERE id=$1::text::uuid", [row["account_id"]]).num_rows == 1 do
      Evidence.worker({:system, "cdc", row["account_id"]}, row, "denied", %{
        reason: "authority_or_target"
      })
    end
  end

  defp outcome(id, value),
    do:
      query(
        "UPDATE cdc_trigger_executions SET outcome=$2 WHERE id=$1::text::uuid AND outcome IS NULL",
        [id, value]
      )

  defp terminal(intent, "completed") do
    [[expected, applied, duplicates]] =
      query(
        """
        SELECT expected_steps,(SELECT count(*) FROM cdc_trigger_effects WHERE intent=i.id),
          (SELECT count(*) FROM cdc_trigger_duplicates WHERE intent=i.id)
        FROM cdc_trigger_intents i JOIN cdc_trigger_executions e ON e.intent=i.id AND e.attempt=i.attempt
        WHERE i.id=$1::text::uuid
        """,
        [intent]
      ).rows

    cond do
      expected != applied + duplicates -> "investigate"
      applied == 0 -> "duplicate"
      true -> "complete"
    end
  end

  defp terminal(_, _), do: "dead"

  @doc "Settles terminal runs once. Unknown runs retain their slots."
  def reconcile do
    Repo.transaction(fn ->
      for [intent, id, run, outcome] <-
            query("""
            SELECT i.id::text,e.id::text,e.run_id::text,e.outcome FROM cdc_trigger_intents i
            JOIN cdc_trigger_executions e ON e.intent=i.id AND e.attempt=i.attempt
            WHERE i.state='running' AND i.due<=now() ORDER BY i.due LIMIT 32 FOR UPDATE OF i SKIP LOCKED
            """).rows do
        settle(intent, id, run, outcome)
      end
    end)
  end

  defp settle(intent, id, run, outcome) do
    case PgFlow.Runs.get_with_states(Repo, run) do
      {:ok, %{status: "started"}} ->
        defer(intent, 2)

      {:ok, %{status: status}} when status in ["completed", "failed", "cancelled"] ->
        result = outcome || terminal(intent, status)
        finish(intent, result)

        query(
          "UPDATE cdc_trigger_executions SET settled_at=now(),outcome=$2 WHERE id=$1::text::uuid",
          [id, result]
        )

      _ ->
        finish(intent, "investigate")
    end
  end
end
