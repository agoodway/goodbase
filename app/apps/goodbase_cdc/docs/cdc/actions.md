# Wave 3 CDC actions

Start with the [trigger setup](../../TRIGGERS.md), including the marker publication, same-Repo PgFlow configuration and explicit account grant. Keep observation mode until a deterministic action passes. Register the generic worker explicitly alongside existing jobs. Remove the entry after draining action rules. CDC and Routines can be excluded independently. Neither a Jido dependency nor a provider client is added to core.

## Product boundary

The product owns the Jido dependency, target and [adapter](../../lib/goodbase/cdc/triggers/action_adapter.ex). An example trigger configuration is

```elixir
config :goodbase, :extra_pgflow_jobs, cdc_actions: GoodBase.CDC.Triggers.ActionJob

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

Omit `spending` for local-only work. The target exports `cdc_schema/0` and `cdc_authorized?/2` like a job. The adapter's `validate/3` must check the exact approved module, schema, and write list. The action, adapter and worker bytecode enter the rule fingerprint. Increment the version and grant again after changing them. Revision backfills are disabled for actions.

For a synchronous Jido action, map keys explicitly and keep Repo writes on the calling process. For example, a product adapter can use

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

The installed Jido version wraps action errors. Check the error shape when upgrading. Keep errors free of input and secrets because Jido can log failures even with silent telemetry.

The outer job has a 60-second timeout, three attempts and a 30-second base delay. The Jido timeout of zero keeps execution inline. Never launch detached work or accept directives. Only return `:denied`, `:stale` or `:investigate` without writes. Raise or return `:retry` for rollback. Success returns `:ok` or `{:ok, canonical_product_uuid}`. The latter records an action result event with the product and call references. Recheck resource ownership and revisions before writing. Only an execution UUID enters PgFlow.

## Paid operation

Apply core migration `20261218020000` before deploying the spending code. It preserves membership rows and supports service identity and generation. After the first service execution, retain the schema on rollback. Restoring non-null user and membership columns would fail. Stop admission, drain workers and retain a compatible reconciliation worker for outstanding calls. Keep spending tables outside publications. The [Wave 2 ledger and controls](../../../../../docs/spending.md) still apply. Wave 3 enables the registry outside tests only with explicit `enabled: true` under `config :goodbase, GoodBase.Spending`. Supply a server-owned `operations` map. The [fake operation fixture](../../test/action_job_test.exs) shows the complete shape. No credentials, production adapter or automatic reconciliation schedule ship here.

* Pin `authority: GoodBase.CDC.Triggers.ActionJob`, `rule: "triage"`, matching permission, a single lifetime call and a provider timeout of 1–50 seconds. Choose fixed provider, project, SKU, data classification, redaction, no tools, immutable digest secret, complete integer prices and bounded quantities including request overhead. Product adapters are trusted code. Disable SDK retries and redirects and enforce limits on the actual outbound request.
* Provision installation, account, principal, account operation, account rule, provider and SKU limits. The principal key uses the user or service UUID and survives generation changes. For a 100-call, USD 5 daily triage cap use `%{"calls" => 100, "money" => 5_000_000_000}` on the account rule. Set separate account-wide ceilings. Missing controls block sending. Configure service delegation separately and allowlist the product target.
* Build a stable redacted request in `request/3` locally under the first step lock. The job exits the transaction, opens the spending root with the intent UUID, and calls Spending with the stable step key. Open, reserve and claim check live authority. Only the committed claim winner sends. The provider adapter must authorize the origin, bound the request, and verify settlement evidence. The job re-enters the bound step before any local write.
* The action sees `ctx.payment` as `:unpaid`, `{:confirmed, call_id, outcome}` or `{:existing, call_id}`. On retry recover a durable product result by call ID or return `:investigate`. Spending retains no raw response. A changed request or a new service execution binding that conflicts with a previous root ends in `investigate`. Review the original call before resolving the local effect. Never create another origin to bypass a conflict.
* Budget denial ends as `budget_exhausted`. Ambiguity ends as `investigate` and retains exposure. Use `Spending.pause/5` on installation for a coordinated stop. For planned maintenance, first set trigger `paused: true` to drain existing runs while stopping admission. A spending stop before opening the root causes a retry. Exhausted retries become dead work eligible for manual replay within the 24-hour window. A stop during reservation or claim requires investigation. Already claimed sends may finish. If authority disappears during a confirmed or ambiguous send, the worker records `investigate` without running the local action. Keep lookup configured while stopped and schedule `sweep/0`, `reconcile/0` and `deliver_alert/0` separately. Review uncertain calls and held CDC slots together. Settlement does not replay the action. Drain and retain evidence before removing workers or credentials.

Run the action file with `mix test test/action_job_test.exs --include logical` from the umbrella on a private logical PostgreSQL instance. For the independent-connection race use a fresh, disposable `MIX_TEST_PARTITION=_action_race_<digits>` and run the same file with `--only committed` instead. The race commits fixtures.
