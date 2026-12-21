# Goodbase CDC phase 2 — PgFlow and Jido triggers

Proposed design for review. A product declares which committed row changes may start work. Each matching rule gets one durable intent per change and account. Execution is asynchronous, may repeat, and always runs under an explicitly authorized account member or service account. Start disabled with no rules or grants.

## Boundary and evidence

- Phase 1 owns optional `goodbase_cdc`, capture, normalization, account resolution, destination registration, durable handoff, acknowledgement and webhooks. Phase 2 contributes a trigger destination and dispatcher inside that app. Phase 3 owns realtime. No trigger depends on webhook delivery, subscribers or a realtime process. No new socket, endpoint, scheduler UI or replication connection.
- Assume `GoodBase.CDC.Change` provides a trusted account ID, schema-qualified table, operation, allowlisted fields, `occurred_at`, `stream`, `lsn` and `change_index`. Require a stable stream identity across reconnects and a new identity when WAL coordinates can be reused. Require stable indexes before filtering. Field selectors below are logical views of the envelope. Old values, primary keys and transaction actors are **not** implied.
- [WalEx configuration](https://github.com/agoodway/walex/tree/v4.10.0#main-options) defaults both durable slots and delayed acknowledgement off. Use the [phase 1 WalEx pin and slot policy](phase-1.md#walex-dependency-decision). For this guarantee require both `durable_slot: true` and `ack_after_processing: true` on a supported PostgreSQL version. [WalEx delivery guarantees](https://github.com/agoodway/walex/blob/v4.10.0/docs/guides/delivery-guarantees.md) describe transaction replay and normal handler returns counting as success. Phase 1 must propagate persistence failure out of the handler, including a returned error tuple converted to a raise. A spawned task or agent mailbox cannot satisfy handoff.
- [GoodBase.PgFlow](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase/lib/goodbase/pgflow.ex) merges boot registrations and handles dynamic worker startup. [GoodBase.Workflows](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase/lib/goodbase/workflows.ex) reads installation-wide data. [Routines.Runs](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/runs.ex) demonstrates recording run ownership in the same Repo transaction. CDC needs its own ownership record even when Routines is absent.

Core and web keep zero references to CDC. CDC depends on core and the existing PgFlow dependency. The [CDC registration](../../README.md#host-configuration) supplies the generic action worker via its PgFlow group. Product modules live in the user umbrella app. A user-supplied adapter with explicit Jido dependencies implements action execution. It may integrate with Routines when installed. Neither optional app imports the other. No automatic exposure through the Routines registry or MCP. Excluding CDC leaves ordinary workers usable. Excluding Routines leaves jobs, flows and independently supplied Jido adapters usable.

## Declaration and matching

Illustrative **proposed** configuration for a product's `app/config/user_app.exs`. The first registration uses today's API. The destination key and rule vocabulary are proposals to coordinate with phase 1. The product installs only the declarations for included apps.

```elixir
config :goodbase, GoodBase.PgFlow,
  jobs: [Desk.Jobs.IndexTicket],
  flows: [Desk.Flows.ReviewTicket]

config :goodbase_cdc, :extra_destinations,
  triggers: GoodBase.CDC.Triggers

config :goodbase_cdc, GoodBase.CDC.Triggers,
  enabled: true,
  action_adapter: Desk.Automation.JidoAdapter,
  limits: [active: 24, active_per_account: 4, matches_per_change: 4],
  rules: [
    index: [
      version: 1, table: "public.tickets", operations: [:insert, :update],
      target: {:job, Desk.Jobs.IndexTicket}, permission: "tickets:view",
      input: %{"ticket_id" => {:after, "id"}},
      writes: ["public.ticket_index"]
    ],
    review: [
      version: 2, table: "public.tickets", operations: [:update],
      transition: {"status", "open", "pending_review"},
      target: {:flow, Desk.Flows.ReviewTicket}, permission: "tickets:review",
      input: %{"ticket_id" => {:after, "id"}, "revision" => {:after, "revision"}},
      serialize_by: "ticket_id", writes: ["public.review_tasks"]
    ],
    triage: [
      version: 1, table: "public.tickets", operations: [:insert],
      equals: %{"channel" => "email"},
      target: {:action, Desk.Actions.SuggestQueue}, permission: "tickets:suggest",
      input: %{"ticket_id" => {:after, "id"}},
      budget: [calls_per_day: 100, input_tokens: 1500, output_tokens: 100,
               usd_cents_per_day: 500],
      writes: ["public.queue_suggestions"]
    ]
  ]
```

An email insert schedules index and triage independently. An open → pending_review update schedules index and review. Another update while pending schedules index only. A delete matches none. To remove an index entry, add a delete job selecting `{:before, "id"}` only if the publication supplies the old key and trusted account. Never infer ownership by looking up a reused primary key.

1. At boot validate unique stable rule names, positive versions, exact tables, operations, field availability and types against the explicit trigger route projection for each operation, including fields used only in predicates. Check permission catalog, worker registration, adapter capabilities, target input schemas, write sets and finite limits. Reject invalid enabled configuration before consuming. Require PgFlow enabled for a live dispatcher. A test boot may prepare definitions without starting workers. Never start a worker per event.
2. Match table and operation first, then AND typed equality tests on the new image and exact before/after transitions. No arbitrary SQL, dynamic atoms, module names from rows or user-provided callbacks. Reject impossible selectors at boot. Quarantine an otherwise applicable rule if a required value is unavailable at runtime, including missing old images or unchanged unavailable TOAST values. Distinguish absent from explicit null. Require appropriate replica identity for transitions. Reject ambiguous account changes at normalization.
3. Project only declared JSON inputs with string keys and bounded sizes (proposed 8 KiB). Never merge row fields into execution metadata. Store IDs preferentially. A reloaded row represents current state, so require a revision check for historical decisions. Skip stale work explicitly.
4. Pin the rule version, configuration digest and grant generation at durable routing. Require a version bump for changed semantics. Keep old handlers until drained or explicitly cancel pending work. Changed or unavailable definitions block dispatch. A deploy must never reinterpret a retry.

## Durable routing and execution

Require PgFlow scheduling and CDC run ownership to share one transaction on the same GoodBase.Repo connection. Reject incompatible trigger configurations before admission with a diagnostic naming the shared transaction requirement. Keep unrelated CDC destinations available. Do not fall back to separate writes or an outbox.

Use the phase 1 destination receipt as the parent, unique on `(stream, lsn, change_index, account_id, destination)`. In the phase 1 capture transaction persist the first routing decision, including zero matches, and its bounded set of child intents. Commit before WAL acknowledgement. A match records eligibility for later checks and never authorizes execution by itself. Reuse the shared receipt and retention machinery where possible. A duplicate parent reuses its original decision even across deploys. Never rematch previously captured changes when an account enables a rule.

Each child has a unique parent plus rule ID and version, an opaque UUID, account, grant reference, projected input, source time, status, attempt counters, next due time, optional serialization key and sanitized reason. Keep a separate execution history keyed by intent and attempt with a unique PgFlow run ID. Source time measures lag, never uniqueness. Persist permanent routing failures as bounded reason records. If fan-out exceeds the cap, quarantine the entire trigger decision without partial selection. If any required durable write fails, abort handoff. Once durable, a slow target cannot delay WAL acknowledgement.

| Stage | Contract |
| --- | --- |
| Pending or deferred | Poll due rows fairly across accounts. Lock candidates with `FOR UPDATE SKIP LOCKED`. Recheck grant, freshness and limits. Disabled grants cancel pending work. Temporary capacity shortage defers without spending an attempt. |
| Admitted | In one short `GoodBase.Repo.transact` reserve capacity, create the execution, enqueue, attach the returned run ID and mark running. Roll back on any error. Use the same Repo connection throughout. Verify rollback with the pinned PgFlow version before enabling this path. |
| Running | Pass only an opaque execution ID through PgFlow. A target prologue compares `PgFlow.Context.run_id` with the stored run ID, verifies the account, expected module and active execution, rebuilds scope and validates projected input. Each effectful step repeats the checks. Refuse unbound invocations, including direct invocation through another registry. |
| Settled | A periodic reconciler reads tracked runs through `PgFlow.Runs.get_with_states/2`, combines terminal state with the recorded business outcome and releases slots once. Missing or ambiguous runs enter investigation with the key held. Alert on age. Never launch a replacement on timeout alone. |

Use `PgFlow.enqueue/2` for a job and `PgFlow.start_flow/2` for a multi-step flow. Require CDC-aware targets that use the prologue. Existing arbitrary modules need a product wrapper. The action target enqueues the generic CDC job which calls the configured adapter, for example `Jido.Exec.run(action, params, %{scope: scope, execution_id: id}, max_retries: 0)`. Map validated keys to the action schema without creating atoms from input. Persist a small outcome code and product record reference. Reject unsupported directives or untracked background work. Never put scopes, prompts or model responses in run inputs, outputs or errors.

This adds a database hop and durable state for deduplication, ownership and independent backpressure. Direct enqueue in the WalEx handler would couple replication health to worker availability. A unique intent prevents duplicate scheduling on replay but cannot make external effects exactly once.

## Authorization and isolation

Follow [the account and action conventions](https://github.com/agoodway/goodbase/blob/main/app/AGENTS.md). A deployment rule is an allowlist. Each account must separately opt in by granting a rule version to an active delegated membership or service account in that account. Require a catalogued management permission and the target permissions to delegate, refuse impersonated grants, and audit creation, revocation and replay via `GoodBase.Audit.log/4` inside the authorized transaction. Record who granted access separately from who executes. A WAL record conveys no authority from its writer.

Consent applies at source commit. During capture, match only commits strictly after the grant activation boundary in the same source generation. Establish that boundary from a committed activation marker ordered in the source WAL. Never use capture time, wall clocks or an LSN sampled before the grant commits. Exclude the activation transaction itself. Block admission when continuity is uncertain until a trusted boundary is established. Re-enabling a revoked grant starts a new generation and cannot revive old intents.

Processing existing records requires a separate, explicit backfill authorization. Run a scoped, cancellable background job over authorized current records with progress tracking, spending limits and duplicate protection against overlapping live work. Recheck both authorizations before each batch and effect. Revocation stops pending work. Backfill never replays the WAL backlog.

Bind each grant to one identity type and immutable ID. Delegated execution stops when the membership loses access. A service account has its own permissions, audit identity, revocation controls and optional spending cap. It cannot log in interactively and survives departure of the person who configured it. Changing identity requires a new grant. Never substitute a different identity on retry.

Service accounts require new core support for authorization scopes and audit attribution. Disable service-account grants until those capabilities exist. Never impersonate a human to bridge that gap.

Rebuild `GoodBase.Accounts.Scope` from current execution identity and account records at dispatch, each retry and each privileged step. Check active grant generation, account status, permissions, resource visibility and account predicates on every lookup. Use `GoodBase.Authorization.permission_transaction/3` for writes and recheck the grant inside the transaction. Routines integration also requires `routines:run` for action invocation. Domain permissions still apply. No admin fallback. Denial is terminal and revocation stops future effects. An already sent external request cannot be recalled.

### Run visibility through Routines

Each rule defaults to `visibility: :private`. An optional product adapter may expose a read-only summary through Routines and MCP with `:account` or `:owner` visibility and an explicit `expose` field list. Require current `routines:view`, account membership and applicable resource permissions on every list and detail read. Filter before pagination and counts. For `:owner`, require the caller to match the recorded delegated user. A service account has no implicit human owner. Deny access if ownership cannot be proven.

Limit summaries to approved fields such as status, duration, cost and a separately sanitized, schema-validated result. Exclude raw prompts, model responses, credentials and internal state. Enforce both the recorded and current rule restrictions. Visibility never grants replay or execution rights.

Scope inspection and replay through the CDC ownership record. Return not found across accounts. Keep raw workflow administration installation-only. If a product deliberately starts a separate Routines flow from an action, use `GoodBase.Routines.Runs.start_flow/3` with context for ownership and separately enforce lineage, budgets and idempotency. Disallow detached child flows by default.

## Retries, concurrency and recursion

- **Dispatch failures.** After rollback, conditionally reschedule the still-pending intent with jittered exponential delay (5 seconds to 5 minutes, eight attempts). Database unavailability leaves the durable row for the next poll. Missing compiled definitions pause the rule and alert. Never fall back to synchronous execution.
- **Execution failures.** PgFlow alone retries transient step failures. Proposed target policy is three total attempts per step, 30-second base delay and 60-second timeout. Configure in job or flow definitions as in [DeliverJob](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase/lib/goodbase/audit/deliver_job.ex). Bound total flow steps and runtime too. Raise sanitized transient failures. Persist permanent invalid input, revoked access or policy denial as terminal outcomes and return normally, with downstream steps gated on that outcome. Exhaustion dead-letters the intent. Disable nested provider and Jido retries.
- **Effect safety.** Use a stable key derived from intent ID and logical step/effect across attempts. Commit local effects with a unique receipt in the same transaction. Send the same key to idempotent providers. On uncertain completion without provider deduplication, stop for reconciliation. Authorized manual retry locks a terminal intent, rechecks current policy and budget, preserves receipts and appends an audited execution. Never reset successful effects. Retain dedupe tombstones through the maximum permitted replay horizon and reject older automatic replay. Slot loss requires phase 1 gap recovery and explicit reconciliation.
- **Concurrency.** Use locked database counters in consistent global, account, rule order and a unique active slot per account, rule and serialized key. Hold through retries and flow completion across nodes. Limit PgFlow worker concurrency separately, since one admitted flow can run parallel steps. Round-robin due accounts, cap backlog per account and expire stale work (proposed 24 hours). At saturation record a compact overflow outcome and alert, never silently drop. Serialization prevents overlap only. Phase 1 keyed ordering covers adapter acceptance. It does not guarantee that asynchronous agents start or finish in commit order. Use version-conditional writes for indexes or other projections.
- **Recursion.** Restrict publications and rule sources to explicit product tables. Exclude CDC receipts, grants, usage, PgFlow, PGMQ, audit and delivery internals. Build a source-to-write graph across all rules, including agent tools and indirect database writes. Reject self-edges and cycles at boot. Require complete write declarations and enforce allowed effects in product contexts. Prefer a separate suggestions table over updating the triggering ticket. A new write has a new LSN. Process metadata and dedupe keys cannot break WAL loops. Propagate root intent and depth for explicit child work, default depth zero. Do not infer lineage across WAL. Bound unknown feedback via rate limits and a per-rule circuit breaker that pauses dispatch on sustained bursts and requires audited recovery.

## Agent examples and spend

**Queue suggestion.** The triage action loads an authorized ticket, redacts contact details and passes bounded text as untrusted data to a fixed classifier. Allow only a known queue ID and confidence in the response. Validate queue ownership, recheck ticket revision and insert one suggestion for human review. No tools or ticket mutation. Invalid output ends the attempt as a policy failure.

**Review coordinator.** The review flow can call a product action that routes a fixed `ticket.review_requested` signal to an account-specific Jido agent. Follow [AgentTools](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/mcp/agent_tools.ex) for synchronous calls and [Runs](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/runs.ex) for account-prefixed instance IDs and server-built subjects. Send an execution reference, never a caller-supplied subject. The agent may call one authorized checklist lookup and propose a review task. Persist the task idempotently before reporting completion. Treat process state as disposable. A signal acknowledgement alone cannot prove success. A crash after persistence recovers the receipt. This variant is deterministic and needs no model.

### Shared spending controls

Use one shared Goodbase spending service across CDC, Jido, PgFlow, MCP and product code. It owns durable reservations, idempotent settlement, usage metering, budget alerts and kill switches. Count each provider call once even when several integrations wrap it. Track calls, tokens and other priced units using integer monetary amounts. CDC supplies account, execution identity, rule, execution and call identifiers. Rule budgets constrain shared spending and cannot override broader limits.

Default model access to off. Block paid execution when shared controls are unavailable while allowing unpaid work. Require a fixed provider/model, approved data policy, maximum price, token limits, tool allowlist and finite call count. Before **each** paid call atomically reserve worst-case cost and calls against installation, account, applicable service account and rule UTC-day limits plus the execution cap, including retries. For triage allow one call per attempt and stop at either 100 calls or $5 per account per day, whichever comes first. Count prompt overhead. Settle actual usage once, retain uncertain charges conservatively and fail closed on missing prices. Defer until reset only within the freshness window. Otherwise record budget exhaustion. Include a global kill switch checked before outbound calls. Do not hold database locks during network I/O.

### Uncertain provider charges

The shared spending service distinguishes estimates, confirmed usage and uncertain charges. If a request may have reached the provider, keep its reservation against the original budget period. A timeout alone neither releases funds nor confirms a charge. Do not automatically retry a request that could duplicate an effect or charge.

Reconcile by provider request ID when authoritative per-call evidence is available. Settle actual cost once or release the reservation on confirmed non-billing. Route inconclusive cases, including providers with only aggregate usage, to authorized administrators. Keep the hold until explicit resolution. Audit each adjustment with actor, evidence reference, reason and amounts.

## Verification and rollout

Ship in observation mode first, counting matches and denials without executing or retaining row bodies. Enable one account and a deterministic job before flows, then opt in paid actions. Track lag from `occurred_at`, oldest pending age, queue depth, duplicate receipts, active slots, retries, denials, loop trips, dead letters and reserved versus settled spend. Use bounded rule and reason labels. Keep account and execution IDs in restricted diagnostics. Pause admission independently of capture. Drain or cancel tracked work before removing a worker or excluding CDC.

Acceptance requires the following tests against real PostgreSQL where transaction behavior matters.

| Scenario | Required result |
| --- | --- |
| Delay capture across activation, revoke and re-enable, then overlap an authorized backfill with live changes | No pre-grant or same-commit triggers, no revived intents, no duplicate effect for the same record revision. Cancellation stops pending backfill work. |
| Replay a transaction after commit before acknowledgement, with two changes sharing an LSN and a rule deploy between deliveries | Both indexes survive. Each original match has one intent. No new rule fires on replay. Failed receipt persistence prevents acknowledgement. |
| Exercise the three example mappings, null versus missing, delete without identity, forbidden fields and cycles | Exact expected fan-out. Invalid configurations fail before consumption. Incomplete runtime inputs produce sanitized quarantine records. |
| Prepare definitions with `PgFlow.Worker.Bootstrap.prepare/2`, test both `PgFlow.enqueue/2` and `PgFlow.start_flow/2` with forced ownership failure after scheduling and a separate crash after commit | Rollback leaves no runnable work, ownership record or capacity reservation. Recovery finds one committed run. Worker restart and duplicate completion release capacity once. |
| Remove the grant creator, then revoke the service account between steps | Delegated work for the removed member stops. Independently authorized service work continues until revoked. Audit records distinguish both actors. |
| List and fetch private, owner and account runs through Routines and MCP as owner, peer and foreign user, then revoke view permission | Only authorized summaries and counts are visible. Service-account creator gains no owner access. Raw results never appear. |
| Forge execution references, revoke membership between steps and request another account's run | No unauthorized reads, writes or calls. Denials never retry. No sensitive payload in run history or logs. |
| Simulate a timeout followed by duplicate billing confirmations, confirmed non-billing or aggregate-only usage | Settle once, release once or retain for audited review respectively. No unsafe retry occurs. |
| Race a CDC call and a non-CDC call against the same account budget and repeat settlement | Only affordable calls proceed. Each provider call is charged once. Paid work stops if the shared service is unavailable. |
| Race two nodes at capacity and at the final cent, inject provider timeout, duplicate signal and agent restart | No slot or budget overshoot, unrelated accounts progress, one local effect, ambiguous remote calls held for review. |
| Configure a separate PgFlow Repo | Trigger admission stays disabled with a configuration error. Webhooks and realtime remain available. |
| Disable PgFlow, remove Routines, then exclude CDC in separate boot tests | Enabled triggers fail closed without workers. Jobs and flows work without Routines. Core boots without CDC. No webhook or realtime dependency. |
