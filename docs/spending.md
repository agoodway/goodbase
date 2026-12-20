# Shared spending in Goodbase

## Control window rollout

Apply the control-window and window-generation migrations before starting the
updated workers. Stop old writers during the upgrade so they cannot allocate
new calls against superseded buckets. The generation migration locks the calls
table and adds the current UTC day's existing service charges and reservations
to their independent daily counters. Reverting across a window switch requires
reconciling the active counters before resuming paid execution.

## Shared provider controls

[GoodBase.Spending](../app/apps/goodbase/lib/goodbase/spending.ex) is a core Elixir context using the writable `GoodBase.Repo`. Apply [20261216091501](../app/apps/goodbase/priv/repo/migrations/20261216091501_create_spending.exs) with the normal core migrations. Keep these tables out of replication publications. Apply [20261218020000](../app/apps/goodbase/priv/repo/migrations/20261218020000_spending_service_principals.exs) before deploying Wave 3. **Paid execution defaults off outside tests.** Set `enabled: true` and supply a server-owned `operations` map under `config :goodbase, GoodBase.Spending` to opt in. Lookup remains available while dispatch is stopped. Agent uses Spending for paid steps. Support Grok and Search embeddings require explicit paid configuration. No provider credentials are supplied. Maintenance jobs run on their own once enabled (see [Maintenance jobs](#maintenance-jobs)). Existing clients making their own requests remain outside this gate.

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

- `open(scope, operation_string, origin_uuid)` returns `{:ok, execution_uuid}` or `{:error, reason}`. Unregistered operations return `:paused`. The unique account, operation and origin bind a user and membership or a service account and generation. For [CDC actions](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/actions.md) the worker uses `open/4` with the configured authority module and the intent UUID. A server-side adapter checks resource access on open, reserve and claim. A root is its only execution. Children and repeat sends for an existing effect are unsupported.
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

Before enablement, provide trusted adapters, live credential checks, authenticated lookup and callback handling, scoped notifications and retention. Benchmark installation lock contention and the full journal scan. Multi-attempt lineage, capacity controls, an editable price catalog, and denied-admin audit reporting remain outstanding. The [integration test](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/wave3-integration.md) exercises loss of a claiming VM with a synthetic provider. Enabling spending alone starts no workflow or subscription.

### Maintenance jobs

Three PgFlow cron jobs in core, compiled by [20261220090000](../app/apps/goodbase/priv/repo/migrations/20261220090000_compile_spending_jobs.exs), run every minute where `pg_cron` is installed. Each has one attempt and a 120 second timeout:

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

## Historical design appendix

The following Wave 1 proposal is retained for context. Use the instructions above for deployment and recovery.

Wave 1 design against `a13519c`. All Spending APIs, permissions, tables and defaults below are proposals. [CDC phase 2](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/phase-2.md#shared-spending-controls) defines the required guarantees. Start with paid access **off**.

Put `GoodBase.Spending` and its migrations in core, backed by the installation's writable `GoodBase.Repo`. Every integration passes the same execution reference down to the code making a billable request. Only that boundary reserves and settles. A tool invoking a flow invoking an action invoking a model produces one model call. Two separately priced requests produce two calls. This is a control on provider exposure, separate from customer billing, credits and workflow success.

## Where it fits

- [RateLimit](../app/apps/goodbase/lib/goodbase/rate_limit.ex) admits locally and broadcasts increments. Keep it for traffic control. Two nodes competing for the last cent need one transactional decision. [PgFlow](../app/apps/goodbase/lib/goodbase/pgflow.ex) worker concurrency also cannot bound spend across parallel steps or direct product calls.
- [Routines.Runs](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/runs.ex) records account run ownership alongside flow creation. [ActionTools](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/mcp/action_tools.ex) passes scope to Jido and [AgentTools](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/mcp/agent_tools.ex) calls an agent synchronously. None of these events proves a provider received a request. Add explicit execution propagation at these boundaries for opted-in targets. Core imports no optional app. Product apps register operations and adapters through configuration.
- [Phase 1](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/phase-1.md#reader-and-durable-handoff) commits routing before acknowledgement. Never price, reserve, wait for budget or call a provider in capture or destination acceptance. Exclude spending, audit and alert tables from publications. [Phase 3](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/phase-3.md) invalidations, ordinary webhooks, deterministic jobs and unpaid actions need no spending service. A paid follow-up enters through the same gate as any other call.

## Public contract

Expose an Elixir context first. No new network endpoint, automatic MCP tool or raw ledger access. Use opaque UUID references and versioned, validated structs. References identify work and confer no authority.

| Proposed function | Contract |
| --- | --- |
| `open(scope, operation, origin)` | Returns `{:ok, execution_ref}` for an authorized, registered operation. Idempotent by account, operation namespace and durable origin key. Bind immutable owner, policy ceiling and lineage. May join the owner's enqueue transaction. |
| `call(scope, execution_ref, effect_key, request)` | Owns reservation, dispatch and finalization. Returns `{:ok, result, receipt}` on confirmed success, `{:existing, receipt}` for an existing call, or `{:error, code, details}`. Never resends on lookup. Requires execution outside any Repo transaction. |
| `receipt(scope, call_id)`, `usage(scope, filters)` | Return authorized status and totals for a bounded UTC range, with held, uncertain (subset of held), confirmed, administrative estimate and adjustment amounts, quantities and as-of time. Return `:not_found` for foreign references. |
| `set_policy(actor, target, expected_revision, policy, reason)`, `pause(actor, target, expected_revision, paused?, reason)` | Validated, audited compare-and-swap. Return new revision or `:stale`. |
| `resolve(actor, call_id, expected_revision, decision, evidence_ref, reason)` | Restricted investigation command. Apply confirmed usage, confirmed non-billing or explicit administrative disposition once. Return receipt or conflict. |

Receipts contain call ID, state, period, held and confirmed integer amounts, usage where known and a safe outcome code. No response cache in Spending. Products store results separately under the effect key with their own access controls. If a settled result is missing, recover from an authoritative provider lookup or escalate. Never pay again just to reconstruct a response.

Register a fixed provider, billing project, model/version or SKU, approved data classification and redaction policy, allowed tools, price ceiling, max quantities, timeout, attempts and execution limits per operation. Reject unknown or unbounded definitions. A trusted adapter implements `bound(request, policy)` locally, `send_once(request, limits, provider_key)` and optionally `lookup(provider_reference)`. The first computes a conservative quantity vector over the final encoded request. The second enforces that exact request and limits, disables transport retries, redirects and implicit model fallback, and returns one of:

- `{:confirmed, outcome, usage, evidence}` including billable failures
- `{:unbilled, evidence}` with definitive proof
- `{:unknown, reference_or_nil}` whenever billing is ambiguous

Lookup returns the same billing classifications without generating another request for work. Keep reserve, dispatch claim, settle and release internal to the context. Only registered adapters and authorized reconcilers can supply evidence. Restrict provider credentials and outbound access to these adapters. Arbitrary product code with independent credentials can bypass a library. Inventory such paths before claiming installation-wide enforcement.

### Identity and retries

Resolve account and principal from authenticated server context. Reload active account, membership, credentials, grant generation, target permission and resource visibility on entry, retries and immediately before dispatch. Use [Authorization](../app/apps/goodbase/lib/goodbase/authorization.ex) load_scope/2 and permission_transaction/3 for protected writes with current domain checks inside. Never accept a payer, cap, subject or price from model output, row data or tool parameters. Bind a delegated membership and user separately from grant creator. Disable service principals until live authorization and audit attribution support them. Then require an immutable account-bound service ID, revocation and finite daily limits. No creator or admin fallback.

| Caller | Durable binding |
| --- | --- |
| CDC | Resolve intent from stream generation, commit LSN, original change index, account, destination, rule ID and version. Pin config digest and grant generation. Carry intent, execution and run IDs. Verify the actual PgFlow run, module and active ownership on each effect. Respect activation markers, revocation and separate backfill consent. Deduplicate overlapping live/backfill effects by product record revision and operation. |
| PgFlow | Bind run ownership and execution in the same Repo transaction as enqueue/start. Send only an opaque reference. Use logical step, stable fan-out item and effect ordinal across retries. A worker PID or delivery count cannot identify an effect. |
| Jido | Pass execution through action context or a server-built account-scoped signal. Validate it again in the handler. Agent restart, duplicate signal and lost reply reuse the durable key. Disable nested retries and detached work. |
| MCP | Preserve existing tool access, OAuth and domain checks including `routines:run` where applicable. Bind a durable invocation to account, principal, tool and scoped idempotency key with request digest. Require a reusable key for retryable paid tools. Treat client trace metadata and JSON-RPC IDs as correlation only. |
| Product | Create a durable operation, for example a document revision and translation target, before scheduling. Use the same boundary for synchronous calls. Reject unowned or cross-account work. |

Keep a root budget across all child flows, steps, tool calls and manual retries. Each execution also has its own lifetime cap. Children inherit every ancestor restriction and can only tighten it. Default to no children. Bound depth, fan-out and total effects when enabled. Preserve business receipts across replacement executions. An explicit new business operation requires fresh authorization.

Separate the **effect** (root plus logical key) from the **call** (effect plus server-allocated attempt ordinal). Lock the effect to allocate an ordinal. Duplicate invocation returns the existing receipt. Reject changed immutable inputs under the same key using a keyed digest of canonical request and bindings. A retry controller may authorize a new ordinal only after definitive failure with no successful or ambiguous effect, within attempt and lifetime limits. Each new outbound attempt reserves again. Use a stable opaque provider idempotency key per effect within the provider's documented scope and lifetime. Bind evidence to the actual attempt. Never count a replayed provider receipt twice. Disable retry when provider semantics cannot distinguish a new charge from a replay. PgFlow owns transient execution retries. Policy denial and unknown outcomes must stop automatic execution.

## Prices and caps

Recommend USD only in v1. Use integer nanodollars (10⁹ per dollar, 10⁷ per cent), integer quantities and exact intermediate arithmetic. Reject floats, negatives, unsupported currency, overflow and mixed units. Store immutable effective-dated price versions by billing project, provider, SKU and unit. Each line specifies nanodollars per positive block quantity, billing increment, minimum and rounding. Round quantity up to the increment, then round each rational line cost up to a nanodollar and sum, applying contractual minimums. Store provider-confirmed invoice amounts separately when rounding differs. Pin the quote, maximum and rate version on the call. Reject missing, expired, overlapping or above-ceiling rates and revalidate before send. Never reprice historical usage with today's catalog.

Count one outbound call plus distinct units such as uncached input, cached input, generated and reasoning tokens, images, milliseconds or bytes. Include system instructions, tool schemas, wrappers and any fixed fees. Bound unknown cache splits at the most expensive eligible rate. Bound streaming output at the provider, including hidden billable units. Require a proven upper bound for tiers, ancillary fees and server-side tools or disable the operation. An estimate for reporting never authorizes dispatch.

For each applicable bucket and dimension require

```text
confirmed + administrative_estimates + held + requested_maximum <= limit
```

Enforce finite money and call limits for installation, account, applicable service and account/rule per UTC day, plus root and execution across their lifetimes. Recommend an additional account/membership daily cap for delegated users and an operation cap for non-CDC products. Apply configured quantity caps independently. Stable rule IDs span versions and grant rotations. Principal caps span credentials. Zero blocks, missing required limits deny, and changing a policy never resets usage. Use the stricter of pinned execution ceilings and current policy. Lowering below exposure blocks new calls without erasing debt.

### Example — email triage

```elixir
# Proposed product adapter after verifying the CDC execution and ticket revision
alias GoodBase.Spending

with {:ok, ref} <- Spending.open(scope, :triage, verified_origin) do
  Spending.call(scope, ref, {"suggest_queue", ticket_revision}, redacted_request)
end
```

Pin one classifier, no tools, at most 1,500 total input and 100 output tokens, one call per step attempt. Apply the [triage rule](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/phase-2.md#agent-examples-and-spend) at 100 calls and 500 cents per account per UTC day. For illustration, at $2 and $8 per million input and output tokens respectively, hold 3,800,000 nanodollars and one call. For 900 input and 50 output settle 2,200,000 and free 1,600,000. Recommend a three-attempt root ceiling of three calls and 11,400,000 nanodollars at these example rates. Invalid model output still costs money. Validate queue ownership and revision before writing one suggestion.

If a direct product translation and triage each need 3,800,000 with 5,000,000 remaining in their shared account, one waits or fails. A later settlement at 2,200,000 leaves 2,800,000, still insufficient. The translation consumes no triage allowance. Reserve the full amount even if yesterday's typical charge was lower.

## Durable state and transaction protocol

Use core migrations, restrictive foreign keys and a single primary for decisions. Avoid cascading deletion of billing evidence when an account closes. Keep these logical records:

| Record | Keys and invariants |
| --- | --- |
| Policies and prices | Stable scope rows, revision history, pause generation, effective dates and immutable rate lines. Precreate required control rows. |
| Executions and effects | Unique scoped origins and root/effect keys, immutable bindings, attempt history, current disposition and business receipt reference. |
| Calls | Unique effect/ordinal, at most one unresolved attempt per effect, versioned state, quote, usage, timestamps and evidence references. Unique provider request ID within provider and billing project when known. |
| Buckets and allocations | Unique scope kind, canonical scope ID, period and dimension. Use an explicit lifetime sentinel. Each call records its original bucket IDs and deltas once. Nonnegative held, administrative estimate and net confirmed counters. |
| Journal and alert outbox | Append-only transition and correction events with unique command IDs, before/after deltas and transition versions. Unique delivery keys. Rebuild counters from committed journal entries, counting each call once in installation reports. |

Index unresolved calls by state and due time, events by account and time, and outbox by next attempt. Reject duplicate command IDs with conflicting content. Store one usage fact per call even when many budgets constrain it. Never sum across scope levels. Unpaid quantity reporting, if needed, uses a separate idempotent observation keyed by producer and event ID. It cannot authorize paid work or convert an unknown charge to zero.

### One call across nodes

1. **Reserve.** In a short `Repo.transact`, after authorization locks, lock applicable control rows for share, then root, ancestors, execution, effect and call in deterministic order. Insert missing keys with conflict handling and reread under lock. Resolve duplicates before capacity checks. Use database UTC time and half-open days. Create missing counters with unique inserts and lock all affected rows for update in installation, account, principal, rule/operation, root, execution order, then by ID, period and dimension. Enforce all caps together. On success insert a `reserved` call, allocations, journal and threshold events and increase held counters. Any failure rolls back the entire reservation. Never skip a locked budget row. Retry deadlocks or serialization failures with bounded jitter only before dispatch.
2. **Claim.** In a fresh transaction repeat live authorization, policy, price, day and switch checks under the same lock discipline. Recheck total exposure against tightened caps. Atomically change `reserved` to `sending` with a unique claim. Only the process that sees its own successful commit may send once. A losing process returns status. On stale day, pause, expiry or failed authorization, cancel the unsent hold transactionally. Requote under a new reservation if still eligible. A sweeper may cancel unclaimed reservations after 60 seconds using the same conditional transition. Never reclaim a sending claim.
3. **Send.** Immediately invoke the adapter outside all transactions. Reject calls inside an outer transaction because a nested Repo success can still roll back. A claim committed before a pause or midnight counts as in flight in its original period. No database protocol can atomically commit a remote send. Even a crash between claim and socket write can require review.
4. **Finalize.** Lock the same affected records in the same order using original allocations. Validate evidence, compare state and append one transition. Replace held maximum with confirmed usage, freeing the difference, or release on proven non-billing. Count a dispatched request against call limits even on confirmed free failure. Release the call slot only on proof of no dispatch. Preserve attempt history. A repeated identical settlement returns the receipt without another delta. Conflicting evidence opens an incident. Never require a still-active grant, current price or enabled switch to record a liability.
5. **Recover.** On ambiguous commit read by stable key on the primary. Never infer permission to send from a stored `sending` row. Retry evidence persistence only. A lost response, partial stream, missing usage, worker death or failed finalization leaves the full hold. After the provider deadline plus 60 seconds flag stale sends `uncertain` for reconciliation. Mark known ambiguity immediately. A timer cannot settle or release money.

All writers follow the same order including policy edits and reconciliation. Read IDs first and revalidate under lock. Serialize changes to optional cap membership via a stable parent control row. Maintain applicable usage even before an optional limit is enabled. The daily installation row is a deliberate contention point. Measure lock wait and transaction duration, bound lock waits and return `:unavailable` on exhaustion. Keep network calls, alert delivery and arbitrary adapter callbacks out of transactions.

Distinguish workflow capacity from spending. Keep phase 2's locked active slots through workflow retries and completion, including unique account/rule/serialization keys. Release once on verified terminal run state. A terminal run may still have held money. For concurrent provider calls recommend separate installation, account and provider in-flight limits acquired atomically at reservation. Release once on proven cancellation or remote completion. Retain capacity while remote activity is unknown, with audited release if completion is established independently of billing. A capacity delay consumes no attempt. Keep per-worker parallelism and backlog limits too.

## Failures and operator controls

| Condition | Caller action |
| --- | --- |
| `:daily_limit`, `:period_limit` | Return `details.reset_at` as earliest scheduled reset. Defer CDC only if still fresh then (initial maximum age 24 hours from source commit). Otherwise record exhaustion. Reauthorize on wake. |
| `:execution_limit`, `:forbidden`, `:conflict` | Terminal for this invocation. Do not mint a new root or retry with a different identity. |
| `:capacity`, `:unavailable` before claim | Back off with jitter within freshness and retry limits. Recover any existing reservation first. Never fall back to unmetered I/O. |
| `:paused`, `:unpriced`, invalid adapter | Block affected paid work, alert and require explicit remediation. Keep capture and unrelated work available. |
| `:uncertain` or ambiguous business result | Stop downstream effects and automatic retry. Return a safe receipt reference and open review. A billing decision alone cannot prove business failure. |
| Actual exceeds hold | Record the full verified liability even above cap. Freeze the affected SKU, alert immediately and investigate the bound before reopening. The hard admission guarantee depends on enforceable provider maxima. |

Implement a durable global stop plus account, principal, rule, operation and provider stops. Any stop wins. A deployment disable flag can only restrict. Check the primary at reserve and final claim, never rely on cached settings or PubSub propagation. Serialize stop writes against claims, invalidate older unclaimed reservations by generation even across rapid resume, and drain them safely. A stop cannot recall a committed dispatch. Keep status, settlement, reconciliation and alerts running. Require explicit audited resume after resolving the cause. If the primary is unavailable, no fresh claim can succeed.

### Uncertain charges

Poll due rows in bounded batches using `SKIP LOCKED` for work selection only. Claim a short reconciliation lease, commit, query the provider outside locks, then compare the call revision before applying evidence. Accept authenticated per-request billing records tied to the same project, SKU and provider request ID or verifiable idempotency reference. Deduplicate signed callbacks by provider event ID and normalize evidence across poll and callback. Missing search results, aggregate invoices and timeouts are inconclusive. Never allocate an aggregate total heuristically.

Keep unresolved money and quantities against the original day and lifetime buckets across resets, deployments and account closure. New days get independent daily budgets. For example, a 23:59 timeout confirmed at 00:10 adjusts yesterday and the same root. Retry lookup with jitter from one minute to one hour. Escalate missing lookup support immediately and unresolved cases after 24 hours. Keep holds indefinitely pending evidence or explicit administrator resolution. Recommend moving the full held maximum to a separately labeled administrative estimate when evidence is permanently unavailable, preserving unknown quantities conservatively. Never describe it as provider-confirmed. Require independent second approval to reduce exposure without definitive proof. Later evidence posts an idempotent signed correction to original buckets and preserves both decisions. No silent edits, negative net charges or automatic effect replay.

### Visibility, audit and alerts

Recommend new account permissions `spending:view` and `spending:manage`, default unassigned. Managers can tighten account policy within installation ceilings and pause their own account. Restrict global controls, prices, disputed charges and cross-account access to installation administrators. Deny impersonated management. Filter before aggregation, pagination and counts. Spending visibility never implies run access. Preserve phase 2 private-by-default summaries and current resource permissions.

Persist a local journal even without external sinks. Call [GoodBase.Audit.log/4](../app/apps/goodbase/lib/goodbase/audit.ex) inside authorized control and adjustment transactions. Sink enqueue failure rolls back the change. For routine automated transitions use the journal and export asynchronously. Record UTC time, actor and executing identity, account, root, execution, effect and call references, policy and price revisions, outcome, reason, evidence reference, old/new amounts and units. Record denied administrative attempts separately after rollback. Keep prompts, responses, rows, credentials, raw errors and provider payloads out of logs, jobs and alerts. Restrict opaque evidence references to investigators. Retain unresolved records without expiry and compact dedupe keys for the entire allowed replay horizon. Reject older replay. Recommend 13 months of resolved detail subject to product retention requirements.

Emit threshold events transactionally at 80% and 100% of money or calls using confirmed plus administrative estimates plus held, once per bucket, period and threshold. Alert also on first unaffordable request below 100%, sustained denials, old holds, reconciliation backlog, price gaps, switch changes, counter drift and failed alert delivery. Route installation incidents to operators and scoped warnings to authorized account managers. Deliver after commit with dedupe keys, bounded retry and dead-letter review. Alert outages never relax limits. Use bounded telemetry labels for operation, provider, state and reason. Report reserved, uncertain, administratively estimated and settled amounts separately without double counting. Run daily journal-to-counter comparisons and provider reconciliation. On drift pause affected admission, preserve evidence, rebuild under lock and audit before resume.

## Rollout and verification

1. Inventory provider clients, SDK retries, billing projects and direct credential access. Install additive core tables and permissions with paid operations disabled. Boot core alone. Exercise synthetic prices and replay historical sanitized usage in isolated observation counters. Do not dispatch real requests in observation mode.
2. Validate ownership and rollback with deterministic CDC work first. Require the phase 2 same-Repo PgFlow transaction and prologue. Enable one delegated account and one bounded classifier behind small explicit caps. Compare receipts to provider records and test the stop and reconciliation procedures before widening to flows, agents, MCP and product entry points.
3. During mixed-version deploys keep older unguarded workers away from credentials. Expand only after acceptable lock latency, zero unexplained counter drift and verified alert delivery. Roll back by stopping paid admission, draining claims and retaining schema, journal, lookup adapters and reconciliation workers. After database restore fence sends until provider activity since the restore point is reconciled. Never reconstruct paid actions from a CDC snapshot.

### Acceptance tests

Use independent connections to real PostgreSQL, two nodes, synchronized race barriers and a recording fake provider. Assert network request counts, journal deltas and every affected bucket after each scenario. Run `just check` for implementation.

| Exercise | Required result |
| --- | --- |
| Race CDC and direct product calls at the last cent, then last call. Repeat across accounts at installation cap and parallel children at root cap. Inject failure after the first bucket update. | Only affordable claims send. No partial counters, lost updates or negative holds. Unrelated eligible work progresses. |
| Replay same-LSN distinct changes, duplicate a PgFlow delivery, restart Jido and repeat a paid MCP invocation with changed request data. | Distinct indices remain distinct. One provider request per original call, changed input conflicts, wrapper count has no effect. |
| Rotate rule/grant, switch credentials, retry manually and cross midnight. Revoke between reserve and claim. Forge another account's execution. | No reset of lifetime or stable daily caps, no unauthorized send or leaked receipt. New day affects daily limits only. |
| Test fractional rates, block rounding, overhead, cache misses, hidden units, overflow, expired price, partial streaming and actual overrun. | Exact integer totals or pre-send rejection. Partial evidence retains exposure. Overrun records full liability and pauses SKU. |
| Race global pause with claim, expire an unsent reservation, lose the database before and after send, kill the winner after claim. | No post-stop claims, no duplicate dispatch, only unclaimed work expires. Paid work fails closed while independent unpaid paths remain usable. |
| Race duplicate confirmations, non-billing evidence, aggregate-only reports, stale operator decisions and late corrections. | Exactly one applicable transition per command, conflicts visible, original period adjusted once, ambiguous holds retained and audit reconstructible. |
| Cross thresholds concurrently, fail alert delivery and audit enqueue, corrupt a test counter, query as a peer and foreign tenant. | One durable alert per threshold, retriable delivery, protected edits roll back, drift detected and repaired, no sensitive data or unauthorized totals. |
| Boot without CDC or Routines, disable PgFlow, configure a separate workflow Repo and simulate a CDC gap. | Direct metering remains independent. Incompatible triggers stay disabled. No synthesized calls, blocked replication acknowledgement from budget denial or dependency on realtime. |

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
