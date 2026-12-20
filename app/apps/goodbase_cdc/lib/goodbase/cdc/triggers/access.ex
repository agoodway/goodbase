defmodule GoodBase.CDC.Triggers.Access do
  @moduledoc "Account recovery and opt-in read-only summaries. No automatic Routines registration."
  import GoodBase.CDC
  alias Ecto.Adapters.SQL
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.CDC.Triggers
  alias GoodBase.CDC.Triggers.{Dispatch, Rules}

  @doc "Lists sanitized operational failures in this account, independently of Routines."
  def failures(scope) do
    Triggers.human(scope, "cdc:view", fn account ->
      {:ok,
       query(
         """
         SELECT id::text,rule,state,attempt FROM cdc_trigger_intents
         WHERE account_id=$1::text::uuid AND state IN ('dead','investigate')
         ORDER BY due LIMIT 100
         """,
         [account]
       ).rows}
    end)
  end

  @doc "Requeues a dead intent without clearing its prior execution or step receipts."
  def replay(scope, id) do
    Triggers.human(scope, "cdc:replay", fn account ->
      with {:ok, _} <- Ecto.UUID.cast(id),
           row when is_map(row) <- Dispatch.locked(id, account, "dead"),
           {:ok, _, r} <- Dispatch.authorize(row),
           {:ok, _} <- Authorization.authorize(scope, r[:permission]),
           {_, mod} <- r[:target],
           true <- mod.cdc_authorized?(scope, row["input"]) do
        query(
          "UPDATE cdc_trigger_intents SET state='pending',failures=0,due=now() WHERE id=$1::text::uuid",
          [id]
        )

        Triggers.audit(scope, "replay", id)
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  @doc "Resets an installation-wide breaker after administrator review."
  def resume(%Scope{impersonator: nil, admin_api_key: nil, user: %{id: id}} = scope, name) do
    Repo.transaction(fn ->
      unless Scope.superadmin?(scope) and
               query("SELECT 1 FROM users WHERE id=$1::text::uuid AND superadmin FOR SHARE", [id]).num_rows ==
                 1,
             do: Repo.rollback(:unauthorized)

      if query("DELETE FROM cdc_trigger_breakers WHERE rule=$1 AND paused", [name]).num_rows == 0,
        do: Repo.rollback(:not_found)

      {:ok, ^name} = Triggers.audit(scope, "resume", name)
      name
    end)
  end

  def resume(_, _), do: {:error, :unauthorized}

  @doc "Returns at most 100 approved summaries, after resource and audience filtering."
  def list_summaries(scope, opts \\ []) do
    summaries(scope, nil, Keyword.get(opts, :limit, 50))
  end

  @doc "Fetches an exposed execution by UUID. Hidden and missing executions are indistinguishable."
  def fetch_summary(scope, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, [summary]} <- summaries(scope, id, 1) do
      {:ok, summary}
    else
      _ -> {:error, :not_found}
    end
  end

  defp summaries(scope, id, limit) when limit in 1..100 do
    if "routines:view" in Authorization.Catalog.names() do
      Triggers.human(scope, "routines:view", fn account ->
        load_summaries(scope, account, id, limit)
      end)
    else
      {:ok, []}
    end
  end

  defp summaries(_, _, _), do: {:error, :invalid_limit}

  defp load_summaries(scope, account, id, limit) do
    with {:ok, reader} <-
           Triggers.resolve(account, scope.account_user.id, scope.user.id, "routines:view") do
      read_summaries(reader, id, limit)
    end
  end

  defp read_summaries(reader, id, limit) do
    account = reader.account.id
    rules = readable_rules(reader)
    {shared, owned} = Enum.split_with(Map.keys(rules), &(rules[&1][:visibility] == :account))

    rows =
      SQL.stream(
        Repo,
        """
        SELECT e.id::text,i.rule,e.attempt,coalesce(e.outcome,i.state),i.input,v.digest
        FROM cdc_trigger_executions e JOIN cdc_trigger_intents i ON i.id=e.intent
        JOIN cdc_trigger_grants g ON g.id=i.grant_id
          AND g.account_id=i.account_id AND g.rule=i.rule AND g.version=i.version
        JOIN cdc_trigger_versions v ON v.rule=i.rule AND v.version=i.version
        WHERE i.account_id=$1::text::uuid AND ($2::text IS NULL OR e.id=$2::text::uuid) AND i.input IS NOT NULL
          AND (i.rule=ANY($3::text[]) OR (i.rule=ANY($4::text[])
            AND g.executor=$5::text::uuid AND g.membership=$6::text::uuid))
        ORDER BY e.started_at DESC,e.id
        """,
        [account, id, shared, owned, reader.user.id, reader.account_user.id],
        log: false,
        telemetry_event: nil
      )

    {:ok,
     rows
     |> Stream.flat_map(& &1.rows)
     |> Stream.flat_map(&summary(reader, rules, &1))
     |> Enum.take(limit)}
  end

  @statuses ~w(pending running complete duplicate cancelled denied stale dead investigate budget_exhausted)

  defp readable_rules(scope) do
    names = Authorization.Catalog.names()

    for {name, r} <- Rules.rules(),
        r[:visibility] in [:account, :owner],
        is_list(r[:expose]) and r[:expose] != [] and
          r[:expose] -- [:status, :rule, :attempt] == [],
        r[:permission] in names and Authorization.can?(scope, r[:permission]),
        into: %{},
        do: {name, r}
  end

  defp summary(scope, rules, [id, name, attempt, status, input, hash]) do
    r = Map.fetch!(rules, name)
    {_, mod} = r[:target]

    if status in @statuses and Rules.fingerprint(r) == hash and mod.cdc_authorized?(scope, input) do
      fields = Map.take(%{status: status, rule: name, attempt: attempt}, r[:expose])
      [Map.put(fields, :execution_id, id)]
    else
      []
    end
  end
end
