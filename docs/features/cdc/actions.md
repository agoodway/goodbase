# CDC actions

Start with the [trigger setup](triggers.md), including the marker publication, same-Repo PgFlow configuration, and an explicit account grant. Stay in observation mode until a deterministic action passes. The [CDC runtime registration](README.md#host-configuration) supplies `GoodBase.CDC.Triggers.ActionJob`. Select `goodbase:pgflow` on worker nodes. You can exclude CDC and Routines independently. Goodbase core adds neither a Jido dependency nor a provider client.

## Product boundary

The product owns the Jido dependency, the target module, and the [adapter](../../../app/apps/goodbase_cdc/lib/goodbase/cdc/triggers/action_adapter.ex). Here is an example trigger configuration:

```elixir
config :goodbase_cdc, GoodBase.CDC.Triggers,
  enabled: true,
  mode: :observe,
  action_adapter: Desk.ActionAdapter,
  rules: [
    triage: [
      version: 1, table: "public.tickets", operations: [:insert],
      target: {:action, Desk.SuggestQueue}, permission: "tickets:suggest",
      input: %{"id" => {:after, "id"}}, writes: ["public.suggestions"],
      spending: "suggest"
    ]
  ]
```

Omit `spending` for local-only work. The target exports `cdc_schema/0` and `cdc_authorized?/2` just like a job target. The adapter's `validate/3` callback must verify the exact approved module, schema, and write list. The action, adapter, and worker bytecode all enter the rule fingerprint. Increment the rule version and grant again after changing any of them. Revision backfills are disabled for actions.

For a synchronous Jido action, map keys explicitly and keep `Repo` writes on the calling process. A product adapter can run the action like this:

```elixir
def run(Desk.SuggestQueue, %{"id" => id}, ctx) do
  case Jido.Exec.run(Desk.SuggestQueue, %{id: id}, ctx,
         max_retries: 0, timeout: 0, telemetry: :silent) do
    {:ok, %{suggestion_id: ref}} -> {:ok, ref}
    {:error, %Jido.Action.Error.ExecutionFailureError{details: %{reason: :stale}}} -> :stale
    {:error, %Jido.Action.Error.ExecutionFailureError{details: %{reason: :temporary}}} -> :retry
    _ -> raise "unexpected action result"
  end
end
```

The installed Jido version wraps action errors, so check the error shape when upgrading. Keep errors free of input and secrets because Jido can log failures even with silent telemetry.

The outer job has a 60-second timeout, three attempts, and a 30-second base delay. A Jido timeout of zero keeps execution inline. Never launch detached work or accept directives. Return `:denied`, `:stale`, or `:investigate` only when no writes occurred. Raise or return `:retry` to roll back. Return `:ok` or `{:ok, canonical_product_uuid}` on success. Returning a UUID records an `action_result` event with the product and call references. Recheck resource ownership and revisions before writing. Only an execution UUID enters PgFlow.

## Paid operation

Apply core migration `20261218020000` before deploying paid action code. That migration preserves existing membership rows and adds service identity and generation columns to `spending_executions`. After the first service execution, retain the schema on rollback because restoring non-null `user_id` and `membership_id` columns would fail. Stop admission, drain workers, and keep a compatible reconciliation worker for outstanding calls. Keep spending tables outside CDC publications. The [shared spending ledger and controls](../spending.md) still apply. Outside tests, the registry activates only when you set `enabled: true` under `config :goodbase, GoodBase.Spending` and supply a server-owned `operations` map. The [fake operation fixture](../../../app/apps/goodbase_cdc/test/action_job_test.exs) shows the complete shape. Goodbase ships no provider credentials, production adapter, or automatic reconciliation schedule.

* Pin `authority: GoodBase.CDC.Triggers.ActionJob`, `rule: "triage"`, the matching permission, a single lifetime call, and a provider timeout of 1 to 50 seconds. Choose a fixed provider, project, SKU, data classification, redaction setting, empty tool list, immutable digest secret, complete integer prices, and bounded quantities that include request overhead. Product adapters are trusted code. Disable SDK retries and redirects, and enforce limits on the actual outbound request.
* Provision installation, account, principal, account operation, account rule, provider, and SKU limits. The principal key uses the user or service UUID and survives generation changes. For a daily cap of 100 calls and 5 USD on the triage rule, set `%{"calls" => 100, "money" => 5_000_000_000}` on the account rule. Set separate account-wide ceilings. Missing controls block outbound requests. Configure service delegation separately and allowlist the product target.
* Build a stable, redacted request locally in `request/3` under the first step lock. The job exits the transaction, opens the spending root with the intent UUID, and calls `GoodBase.Spending.call/4` with the stable step key. Open, reserve, and claim each verify live authority. Only the committed claim winner sends the request. The provider adapter must authorize the origin, bound the request, and verify settlement evidence. The job re-enters the bound step before any local write.
* The action receives `ctx.payment` as `:unpaid`, `{:confirmed, call_id, outcome}`, or `{:existing, call_id}`. On a retry, recover a durable product result by call ID or return `:investigate`. Spending retains no raw provider response. A changed request or a new service execution binding that conflicts with a previous root ends in `investigate`. Review the original call before resolving the local effect. Never create a new origin to bypass a conflict.
* Budget denial ends as `budget_exhausted`. Ambiguity ends as `investigate` and retains exposure. Call `GoodBase.Spending.pause/5` on the installation for a coordinated stop. For planned maintenance, set trigger `paused: true` first to stop admission while draining active runs. A spending stop before opening the root causes a retry. Exhausted retries become dead work eligible for manual replay within 24 hours. A stop during reservation or claim requires investigation. Already claimed sends may finish. If authority disappears during a confirmed or ambiguous send, the worker records `investigate` without running the local action. Keep provider lookup configured while stopped, and schedule `GoodBase.Spending.sweep/0`, `reconcile/0`, and `deliver_alert/0` separately. Review uncertain calls and held CDC slots together. Settlement does not replay the action. Drain and retain evidence before removing workers or credentials.

From `app/`, run `GOODBASE_APPS=all mix test apps/goodbase_cdc/test/action_job_test.exs --include logical` on a private logical PostgreSQL instance. Omit `GOODBASE_APPS=all` if `goodbase_cdc` is already selected in `app/user_apps.exs`. For the independent-connection race, set a fresh disposable `MIX_TEST_PARTITION=_action_race_<digits>` and run the same file with `--only committed` instead, because the race commits fixtures.
