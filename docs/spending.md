# Shared spending in Goodbase

## Shared provider controls

[GoodBase.Spending](../app/apps/goodbase/lib/goodbase/spending.ex) is a core Elixir context using the writable `GoodBase.Repo`. Apply [20261216091501](../app/apps/goodbase/priv/repo/migrations/20261216091501_create_spending.exs) and [20261218020000](../app/apps/goodbase/priv/repo/migrations/20261218020000_spending_service_principals.exs) with the normal core migrations. Keep these tables out of replication publications. **Paid execution defaults off outside tests.** Set `enabled: true` and supply a server-owned `operations` map under `config :goodbase, GoodBase.Spending` to opt in. Lookup remains available while dispatch is stopped. Agent uses Spending for paid steps. Support Grok and Search embeddings require explicit paid configuration. No provider credentials are supplied. Maintenance jobs run on their own once enabled (see [Maintenance jobs](#maintenance-jobs)). Existing clients making their own requests remain outside this gate.

### Monthly spending by account

Each attempt holds its quoted maximum against both the account total and one category for the UTC calendar month. The same attempt also has to fit its execution lifetime and every mandatory control. For example, with a $100 total, $70 of Agent, $18 of Support and $10 of Search leave $2 across all categories. Two concurrent $2 attempts compete for that last allowance. A $1 settlement releases $1 of the winning hold in both monthly buckets. A lost response keeps the full $2 exposed.

See [account profile settings](account-profiles.md#monthly-provider-limits) and the [adapter contract](provider-adapters.md). Register product slugs in `config :goodbase, GoodBase.Spending, categories: ["translation"]`. The reserved names are `agent`, `support`, `search` and `other`. Legacy names starting with `agent.` use Agent and other uncategorized operations use Other. Preserve the old name, secret and lookup adapter for unfinished work. Use a new operation name when changing the category or principal path.

`GoodBase.Spending.Report.summary/3` and `calls/3` count each call once. Corrections affect its original month and reservation-time profile. A historical call without a financial snapshot has unknown profile attribution. A new call can have no effective profile. Changing assignments, control windows or policy never resets monthly exposure. Usage windows follow current assignments and measure requests or resources separately.

Record the first fully metered UTC day for each provider in the
`GoodBase.Spending` configuration, for example
`provider_coverage: %{"recording" => ~D[2026-12-01], "legacy" => nil}`.
Use a date only when coverage is continuous across all accounts from that day.
Use `nil` for unknown or partial coverage. Reports mark earlier days as gaps
even when the selected month contains no receipts. These dates describe
history only. They do not enable enforcement or change any charges.

### Upgrade an active ledger

1. Back up the database and release configuration. Inventory external credentials, paid transports, incomplete history and the category of every registered operation. Apply core migrations `20261225090200` and `20261225090600`, Support migration `20261225090300` when installed, and vector migration `20261225090400` only on vector installations. Exclude internal ledger, delivery, turn and batch tables from CDC publications.
   Run one migrator at a time. Migration `20261225090600` builds both spending indexes concurrently outside the migration transaction. If interrupted before its version is recorded, inspect the indexes, remove any partial builds of `spending_calls_period_category_profile_id_index` and `spending_executions_account_id_operation_index` with `DROP INDEX CONCURRENTLY`, then rerun migrations.
2. Pause installation admission. Fence old workers and direct credentials. Drain reservations and sends with maintenance running. Quiesce sweep and reconciliation with `maintenance: [sweep: 0, reconcile: 0]` while retaining alerts. Disabling Spending also stops maintenance.
3. With writers fenced, call `GoodBase.Spending.CategoryBackfill.run(operations: %{"agent.example" => "agent"}, limit: 100)` with the complete reviewed operation map until it returns `{:ok, 0}`. Investigate unmapped operations or conflicting allocations before proceeding. Require `GoodBase.Spending.verify(admin, false, "cutover")` to return `{:ok, :balanced}`. Compare monthly totals to provider statements. Keep missing Support and Search history visible as a gap. Wait until next month or temporarily reduce headroom for missing charges.
4. Deploy enforcing readers and writers everywhere. Restore maintenance, reconcile the profile file, and provision controls, price bounds, grants and alert delivery. Run recording canaries before enabling real credentials. Add reviewed account UUIDs to `covered_account_ids` under `GoodBase.Spending` to block legacy provider paths. Verify allowances, denials, alerts and recovery before expanding.
5. To roll back, pause and fence sends, drain in-flight work, and reconcile the prior configuration on an enforcement-capable release. Retain all journal entries, grants, manifests, counters, operation versions, lookup workers and secrets. Reconcile any external activity since a database restore before resuming.

### Service grants

Enable only the permissions and resolvers for installed applications. Merge these entries with existing service configuration.

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  safe_permissions: ["support:paid_reply", "search:paid_embed"],
  resolvers: [support_paid: GoodBase.Support.Paid.Authority,
              search_paid: GoodBase.Search.Vectors.Authority]
```

Give each background principal a finite daily cap and an account-bound grant. Keep separate member and service operations in the same category. Member permissions are `support:create` and `search:query`. Accountless work needs an explicit sponsor. Do not pass the sponsor scope to visitor tools.

### Optional provider settings

For Grok, add `billing: {:spending, member: "support.member.v1", service: "support.service.v1"}` and a positive `max_tokens` to the existing `:goodbase_support, :responder` options. Set `service: nil` to disable anonymous paid replies. Otherwise configure `sponsors` as a map keyed by the owning account UUID or `:accountless`. Each entry contains `account_id`, `service_account_id` and `generation`. Register `GoodBase.Support.Paid.GrokAdapter` with category `"support"`, priced input and output tokens, and a policy containing the exact model, tool names and a conservative positive `overhead_tokens`. Review incomplete turns before retrying a business action. A provisional chunk or an unfinished tool step does not prove completion.

Support workers renew a pending step every 30 seconds. A duplicate trigger leaves an active step alone. After 120 seconds without renewal, a duplicate sends the step for review through the configured responder error path. It never repeats the provider request or tool action.

For each paid Search model in `:goodbase_search, :embedding_models`, set `billing: {:spending, interactive: "search.query.v1", background: "search.embed.v1"}`. Use category `"search"` and `GoodBase.Search.Vectors.SpendAdapter`. Bound `model_id`, `max_inputs`, `max_bytes`, `tokens_per_byte` and `overhead` in policy. The provider's `embed_once/3` must send exactly one request and return indexed vectors, complete token usage and a provider evidence ID. Map payer UUIDs to `service_account_id`, `generation`, `grant_id` and UTC `expires_at` in the model's `grants` map. The optional `sponsor` is a payer UUID for accountless documents, queries and explicit probes. Search rechecks access to the seed document before sending its text and uses refreshed permissions to rank and load results. If a grant fails before dispatch, the worker defers that payer and lets other accounts proceed. Quarantined batches require review. A lease timeout never justifies repackaging uncertain work.

For a covered account, custom Support responders must explicitly declare `billing: :free` to run outside Grok. Use that setting only for a reviewed unpaid path. Preserve the external-processing consent checks even for free providers.

### Calls and budgets

- `open(scope, operation_string, origin_uuid)` returns `{:ok, execution_uuid}` or `{:error, reason}`. Unregistered operations return `:paused`. The unique account, operation and origin bind a user and membership or a service account and generation. For [CDC actions](../app/apps/goodbase_cdc/docs/cdc/actions.md) the worker uses `open/4` with the configured authority module and the intent UUID. A server-side adapter checks resource access on open, reserve and claim. A root is its only execution. Children and repeat sends for an existing effect are unsupported.
- `call(scope, execution_uuid, effect_key, request)` must run outside transactions. It returns `{:ok, outcome, receipt}`, `{:existing, receipt}` or `{:error, reason, details}`. A confirmed free request returns outcome `:unbilled` and consumes one call. Reuse the exact effect key and input for recovery. Changing the request conflicts. An existing receipt never triggers another send, including after cancellation. Uncertain results include `details.id`. A limit denial is `:daily_limit` for a daily control and `:period_limit` for a weekly or monthly one. Both include `details.window` and `details.reset_at`, the UTC start of the next period. Spending never retries business work.
- `receipt(scope, call_uuid)` and `usage(scope, %{from: first_date, to: last_date})` require `spending:view` in the current account. Dates are inclusive UTC dates covering up to 31 days. Receipts contain id, state, revision, period and units. Totals group each call once by state, combining reserved and sending into `"held"`. Add `"uncertain"` separately for total outstanding holds. Estimates, confirmed usage and unbilled dispatches are disjoint. Corrections replace the reported fact and preserve the earlier values in the journal.
- `set_policy(actor, target, revision, limits, reason, opts \\ [])` and `pause(actor, target, revision, boolean, reason)` return `{:ok, new_revision}` or an error. Start at revision zero. Use bounded opaque reason codes and evidence IDs. A live installation administrator provisions controls and resumes stops. Account managers with `spending:manage` may only tighten existing account limits within the current window or pause their account. Neither permission grants run access. Both have empty role defaults and follow the existing Owner and account permission rules. Impersonated changes are denied.
- `policy(scope, target)` reads a control: limits, window, paused, revision, the exposure `used` so far in the current UTC period (held and uncertain included) and `reset_at`, when that period ends. An installation administrator may read any target. A member with `spending:view` may read `account/`, `operation/` and `rule/` targets of the current account. A target without a control returns revision zero, empty limits and a nil window and reset.
- Required targets are `installation`, `account/<account_uuid>`, `principal/<user_or_service_uuid>`, `operation/<account_uuid>/<name>`, `provider/<provider>`, `sku/<sku>` and, when applicable, `rule/<account_uuid>/<stable_rule>`. Use globally unique SKU names. Each requires a string-keyed map with nonnegative integer `"money"` in USD nanodollars and `"calls"`, optionally capped quantities. The execution lifetime ceiling comes from the registered operation. Missing controls block. Current and pinned limits combine by dimension using the smaller value. A service account accrues exposure in a separate daily service bucket regardless of the principal window. Its optional daily cap uses 10,000,000 nanodollars per cent. Zero blocks calls. Changing the cap does not reset usage.
- Each control has one window: `"daily"` (the default), `"weekly"` or `"monthly"`. Pass `window:` to `set_policy/6` to choose it. Omitting it keeps the current window. Periods are UTC: a day, an ISO week starting Monday, or a calendar month. Buckets are named `<YYYY-MM-DD>/<target>`, `week/<monday>/<target>` and `month/<first>/<target>`. Changing a window adds a generation suffix to subsequent bucket names. Only a live installation administrator may change a window. The new window counts only calls reserved after the change, so spend earlier in the period is not carried over. Calls already reserved stay in the buckets they were allocated.

The installation control row serializes ledger mutations across connections. This favors correctness at low volume and limits throughput. Each reservation records its bucket keys, maximum, rate lines, version and control revisions. Any revision change invalidates the pending claim. Time comes from PostgreSQL. The provider receives the call UUID as its idempotency reference only after the sending claim commits. The ledger stores HMACs of effect and request data, never provider responses. Keep the digest secret stable. Use the same immutable operation identity for the entire replay horizon.

### Operations and recovery

The [recording adapter and registry fixture](../app/apps/goodbase/test/goodbase/spending_test.exs) define the synthetic contract. Each operation pins one provider, billing project, SKU, permission, classification, redaction policy, tool list, lifetime limits, timeout in seconds, quantity bounds and price ceiling. A single quote applies over Unix seconds `[starts, ends)`. Each line has integer rate, block, increment and monetary minimum. The adapter must validate the origin locally, bound the final request including overhead, enforce the quoted limits and authenticate complete evidence for that call. A definitive evidence ID must be unique within provider and project.

`policy.tools` lists up to 128 unique labels for the tools a request may offer the model. Use `[]` for requests without tools. The list is part of the execution binding. Spending cannot read the opaque request, so `bound/2` must reject any request that offers a tool outside `policy.tools` and count tool definitions in its quantities. Offering a tool is not a paid call. A tool that pays for something opens its own operation.

- `sweep/0` cancels up to 100 expired reservations or flags sends past the provider deadline plus 60 seconds. Reservations expire after 60 seconds. A stale send retains its full charge until resolved.
- `reconcile/0` leases one due uncertain call for lookup by call UUID outside locks. Missing or inconclusive evidence keeps the hold. `resolve(admin, call_uuid, revision, decision, evidence_id, reason)` accepts `:estimate` for the entire hold, or `:unbilled` and `{:confirmed, quantities}` with definitive evidence. An estimate can later be corrected. The administrator is responsible for verifying evidence. No discretionary write-down is supported. A verified overrun posts the liability and pauses the SKU.
- `verify(admin, repair?, reason)` compares all journal deltas to exposure counters under lock. Drift stops admission. Repair rebuilds counters and leaves the stop in place for explicit review and resume. Control changes, drift actions and resolutions call Audit inside the transaction.
- `deliver_alert/0` leases one outbox key. Monthly financial thresholds can notify opted-in account members with live `spending:view`, deduplicated independently of notification retention. Configure the optional operator `:alert_sink` module under `config :goodbase, GoodBase.Spending`. Its `deliver(key)` must deduplicate and return `:ok` on success. Delivery uses exponential delays. Review rows with eight attempts and a non-null due time manually. Alerts cover 80% and 100% thresholds, period denials, switches, uncertainty, overdue lookups, conflicting settlements, overrun and drift.

Before enablement, provide trusted adapters, live credential checks, authenticated lookup and callback handling, scoped notifications and retention. Benchmark installation lock contention and the full journal scan. Multi-attempt lineage, capacity controls, an editable price catalog, and denied-admin audit reporting remain outstanding. The [integration test](../app/apps/goodbase_cdc/docs/cdc/wave3-integration.md) exercises loss of a claiming VM with a synthetic provider. Enabling spending alone starts no workflow or subscription.

### Maintenance jobs

Three PgFlow cron jobs in core, compiled by [20261220090000](../app/apps/goodbase/priv/repo/migrations/20261220090000_compile_spending_jobs.exs), run every minute on their [recurring schedules](workloads.md#recurring-schedules). Each has one attempt and a 120 second timeout:

| Job | Calls | Stops when | Default cap |
| --- | --- | --- | --- |
| `GoodBase.Spending.SweepJob` | `sweep/0` | a batch returns fewer than 100 | 50 batches |
| `GoodBase.Spending.ReconcileJob` | `reconcile/0` | `:idle` | 100 lookups |
| `GoodBase.Spending.AlertJob` | `deliver_alert/0` | `:idle` | 100 deliveries |

Every run also stops at its cap, at a 30 second budget checked between calls, or on error (`ReconcileJob` continues past individual lookup errors so one failing provider does not starve other calls, stopping after 10 consecutive errors or on `:transaction`). The next minute resumes. A lookup or sink call that blocks counts against the job timeout, so adapters must bound their own calls. `SweepJob` takes a non-blocking session advisory lock (`spending_sweep`) so overlapping sweeps return `:skipped` immediately instead of queuing behind the installation lock; `ReconcileJob` and `AlertJob` lease rows with `SKIP LOCKED`.

- All three return at once unless `enabled: true`. Disabling leaves held money and pending alerts in place until re-enabled.
- Dispatch stops do not apply. Sweeping only releases holds or marks sends uncertain, lookups never send, and alerts matter most during a stop.
- `AlertJob` runs when an operator sink or account threshold delivery is active. An operation whose adapter lacks `lookup/1`, or whose provider, project or SKU changed, stays uncertain and is leased again later.
- Tune with `maintenance: [budget_ms: 30_000, sweep: 50, reconcile: 100, alerts: 100]` under `config :goodbase, GoodBase.Spending`. A cap of `0` turns that job off.
- Each run emits `[:goodbase, :spending, :maintenance, :stop]` with measurements `duration`, `calls`, `processed`, `settled`, `pending` and `errors`, and metadata `task` (`:sweep`, `:reconcile`, `:alerts`) and `result` (`:drained`, `:cap`, `:budget`, `:error`, `:disabled`, `:skipped`). Events carry no ids, keys or error details.

Most model APIs offer no lookup by idempotency key, so uncertain model calls usually stay uncertain until an administrator calls `resolve/6`.

### PostgreSQL regression tests

From `app/`, use an isolated `MIX_BUILD_PATH`, `MIX_ENV=test` and `GOODBASE_APPS=goodbase,goodbase_web`. Run `mix test apps/goodbase/test/goodbase/spending_test.exs apps/goodbase/test/goodbase/spending` with a dedicated `MIX_TEST_PARTITION`. For independent committed connections use a **fresh** partition matching `_spending_race_<digits>` for each of `SPENDING_RACE=money`, `calls` and `duplicate` and append `--only committed`. These runs leave committed fixtures in their disposable databases. Keep partitions short: the database name, including any worktree prefix, is cut at 63 characters, and cut names can collide.

## Category backfill

Pause installation-wide paid admission. Drain reservations and sends, isolate
old workers and direct credentials on every host, then stop sweep and
reconciliation. In the GoodBase.Spending configuration set
`maintenance: [sweep: 0, reconcile: 0]` and
`category_backfill: [operations: reviewed_map, old_writers_isolated: true, credentials_isolated: true]`
only after verifying both isolation steps. Review every operation assignment and
the review digest in [Data migrations](data-migrations.md) before approval (the
installation pause revision and journal watermark are bound automatically
server-side, or inspectable via `GoodBase.DataMigration.Operations.get/2`). Approval
acquires a persistent writer fence. Journal drift, unknown
mappings and conflicting allocations require investigation. Revoke to abandon
and release the fence, including after expiry. Committed history remains.
Before restoring maintenance, credentials and admission, use authenticated
`GoodBase.Spending.verify/3` to reconcile balances against the journal for
each affected account and review unresolved holds. Sign off separately.
Completion and abandonment both leave paid admission paused.
