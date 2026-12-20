defmodule GoodBase.CDC.Triggers.Service do
  @moduledoc "Opt-in account-wide service authority for pinned CDC workflows."
  @behaviour GoodBase.Authorization.Execution
  import GoodBase.CDC
  alias GoodBase.{Authorization, Repo, ServiceAccounts}
  alias GoodBase.CDC.Triggers.{Backfill, Dispatch, Rules}

  @doc "Checks the deployment allowlist and rejects owner-only visibility."
  def enabled?(r) do
    {_, mod} = r[:target]
    opts = Application.get_env(:goodbase, ServiceAccounts, [])

    opts[:resolvers][:cdc] == __MODULE__ and r[:visibility] != :owner and
      mod in Application.get_env(:goodbase_cdc, __MODULE__, []) and
      r[:permission] in ServiceAccounts.safe_permissions()
  end

  @doc "Loads a live service scope, raising on transient authority failures for worker retry."
  def load(account, principal, ref, permission) do
    with {:ok, scope} <- Authorization.load_execution_scope(account, principal, {:cdc, ref}),
         {:ok, _} <- Authorization.authorize(scope, permission) do
      {:ok, scope}
    else
      {:error, :unavailable} -> raise "CDC authority unavailable"
      _ -> {:error, :denied}
    end
  end

  @doc "Limits non-run references to the current locked admission, replay or scan callback."
  def preflight(ref, fun) do
    previous = Process.put(__MODULE__, ref)

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  @impl true
  def resolve_execution(ref) do
    with true <- Repo.in_transaction?() and Dispatch.live?(),
         {:ok, ^ref} <- Ecto.UUID.cast(ref),
         [[row, hash]] <- lookup(ref),
         true <- row["run_id"] != nil or Process.get(__MODULE__) == ref,
         r when is_list(r) <- Rules.rules()[row["rule"]],
         true <- enabled?(r) and Rules.fingerprint(r) == hash,
         true <- current_target?(row, r),
         true <- Backfill.allowed?(row, r) do
      {:ok,
       %{
         account_id: row["account_id"],
         principal: {:service_account, row["service_account_id"], row["service_generation"]},
         grant_id: row["grant_id"],
         generation: row["generation"],
         purpose: row["rule"],
         ceiling: [r[:permission]],
         constraints: Map.take(row, ~w(rule version intent backfill run_id))
       }}
    else
      _ -> {:error, :denied}
    end
  end

  defp current_target?(%{"intent" => nil}, r), do: r[:revision_key] != nil

  defp current_target?(row, r) do
    {_, mod} = r[:target]
    {_, worker} = Rules.worker(r)

    Rules.input?(mod, row["input"]) and
      (is_nil(row["run_id"]) or row["slug"] == to_string(worker.__pgflow_slug__()))
  end

  defp lookup(ref) do
    query(
      """
      WITH work AS (
        SELECT i.id AS intent,i.grant_id,i.backfill,i.input,NULL::uuid AS run_id,NULL::text AS slug
        FROM cdc_trigger_intents i WHERE i.id=$1::text::uuid AND i.state IN ('pending','dead')
        AND i.occurred_at>now()-interval '24 hours'
        UNION ALL
        SELECT NULL,b.grant_id,b.id,NULL,NULL,NULL FROM cdc_trigger_backfills b
        WHERE b.id=$1::text::uuid AND b.state='scanning'
        UNION ALL
        SELECT i.id,i.grant_id,i.backfill,i.input,e.run_id,p.flow_slug
        FROM cdc_trigger_executions e JOIN cdc_trigger_intents i ON i.id=e.intent AND i.attempt=e.attempt
        JOIN pgflow.runs p ON p.run_id=e.run_id AND p.status='started'
        WHERE e.id=$1::text::uuid AND e.outcome IS NULL AND i.state='running'
        AND i.occurred_at>now()-interval '24 hours' AND p.input=jsonb_build_object('execution_id',$1::text)
        AND EXISTS(SELECT FROM pgflow.step_tasks t WHERE t.run_id=e.run_id AND t.status='started')
      )
      SELECT to_jsonb(w)||to_jsonb(g),v.digest FROM work w JOIN cdc_trigger_grants g ON g.id=w.grant_id
      JOIN cdc_trigger_versions v USING(rule,version)
      WHERE g.stream=$2 AND g.service_account_id IS NOT NULL AND g.revoked_at IS NULL AND g.boundary IS NOT NULL
      AND g.gap=(SELECT coalesce(max(id),0) FROM cdc_gaps WHERE stream=g.stream)
      AND EXISTS(SELECT FROM pg_replication_slots p JOIN cdc_streams s ON s.source->>'slot'=p.slot_name
        WHERE s.stream=g.stream AND p.database=current_database() AND p.plugin='pgoutput'
        AND p.wal_status IN ('reserved','extended') AND NOT p.temporary)
      AND (w.intent IS NULL OR EXISTS(SELECT FROM cdc_trigger_intents i WHERE i.id=w.intent
        AND i.account_id=g.account_id AND i.rule=g.rule AND i.version=g.version))
      FOR SHARE OF g
      """,
      [ref, config()[:stream]]
    ).rows
  end

  @impl true
  def authorize_resource(_, _, nil, _), do: :ok
  def authorize_resource(_, _, _, _), do: {:error, :denied}
end
